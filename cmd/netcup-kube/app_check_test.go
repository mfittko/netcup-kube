package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// The CLI child process of a test sends every address check to TEST_HTTPS and trusts the certificates in the file TEST_CA.
func init() {
	address := os.Getenv("TEST_HTTPS")
	if address == "" {
		return
	}
	pool := x509.NewCertPool()
	pem, err := os.ReadFile(os.Getenv("TEST_CA"))
	if err != nil || !pool.AppendCertsFromPEM(pem) {
		panic("TEST_CA holds no certificate")
	}
	addressTransport = &http.Transport{
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, network, address)
		},
		TLSClientConfig: &tls.Config{RootCAs: pool, Time: func() time.Time { return now() }},
	}
}

// testNow is the clock of the child process.
var testNow = time.Date(2026, 1, 2, 0, 10, 0, 0, time.UTC)

// addressServer answers each host by its first label. It records the requests.
type addressServer struct {
	*httptest.Server
	mu       sync.Mutex
	requests []string
}

func newAddressServer(t *testing.T, f *appFixture) *addressServer {
	t.Helper()
	var trusted bytes.Buffer
	certificates := map[string]*tls.Certificate{}
	issue := func(host, name string, notAfter time.Time, trust bool) {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		template := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{name}, NotBefore: testNow.AddDate(-1, 0, 0), NotAfter: notAfter,
			IsCA: true, BasicConstraintsValid: true}
		der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
		if err != nil {
			t.Fatal(err)
		}
		certificates[host] = &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
		if trust {
			_ = pem.Encode(&trusted, &pem.Block{Type: "CERTIFICATE", Bytes: der})
		}
	}
	later := testNow.AddDate(1, 0, 0)
	for _, host := range []string{"ok.example", "missing.example", "error.example", "redirect.example", "closed.example", "garbage.example"} {
		issue(host, host, later, true)
	}
	issue("soon.example", "soon.example", testNow.Add(certificateMargin), true)
	issue("later.example", "later.example", testNow.Add(certificateMargin+time.Second), true)
	issue("expired.example", "expired.example", testNow.Add(-time.Second), true)
	issue("name.example", "other.example", later, true)
	issue("issuer.example", "issuer.example", later, false)

	s := &addressServer{}
	s.Server = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		s.mu.Lock()
		s.requests = append(s.requests, req.Method+" "+req.Host+req.RequestURI)
		s.mu.Unlock()
		if req.Header.Get("Authorization")+req.Header.Get("Cookie") != "" {
			t.Errorf("the request to %s holds credentials", req.Host)
		}
		w.Header().Set("X-Private", secretMarker)
		status := http.StatusOK
		switch req.Host {
		case "missing.example":
			status = http.StatusNotFound
		case "error.example":
			status = http.StatusInternalServerError
		case "redirect.example":
			w.Header().Set("Location", "https://ok.example/"+secretMarker+"%zz") // An http.Client quotes this invalid value.
			status = http.StatusFound
		case "closed.example", "garbage.example":
			conn, _, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			if req.Host == "garbage.example" {
				_, _ = io.WriteString(conn, secretMarker+"\r\n\r\n") // The error of the transport quotes this line.
			}
			_ = conn.Close()
			return
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, secretMarker)
	}))
	s.Config.ErrorLog = log.New(io.Discard, "", 0)
	s.TLS = &tls.Config{GetCertificate: func(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
		if c := certificates[hello.ServerName]; c != nil {
			return c, nil
		}
		return nil, errors.New("unknown host")
	}}
	s.StartTLS()
	t.Cleanup(s.Close)
	ca := filepath.Join(f.state, "ca.pem")
	writeFile(t, ca, trusted.String(), 0600)
	f.env = append(f.env, "TEST_HTTPS="+s.Listener.Addr().String(), "TEST_CA="+ca)
	return s
}

// takeRequests returns the requests since the last call.
func (s *addressServer) takeRequests() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	text := strings.Join(s.requests, "\n")
	s.requests = nil
	return text
}

const checkCalls = getProxy + getAdmin + "ctx-b -n platform get pods -o json\nctx-b -n platform get events -o json\nctx-b -n platform get ingresses -o json\n"

const leakedMessage = `"message":"` + secretMarker + `"`

// ownedPod is a pod of a ReplicaSet. status holds the fields after the phase.
func ownedPod(name, replicaSet, ready, status string) string {
	return `{"metadata":{"namespace":"platform","name":"` + name + `","creationTimestamp":"2026-01-01T00:00:00Z","ownerReferences":[{"kind":"ReplicaSet","name":"` + replicaSet + `"}]},` +
		`"spec":{"containers":[{"env":[{"name":"A","value":"` + secretMarker + `"}]}]},` +
		`"status":{"phase":"Running",` + leakedMessage + `,"conditions":[{"type":"Ready","status":"` + ready + `",` + leakedMessage + `,"lastTransitionTime":"2026-01-01T00:00:00Z"}]` + status + `}}`
}

func warningEvent(kind, name, reason, fields string) string {
	return `{"metadata":{"namespace":"platform","creationTimestamp":null},"type":"Warning","involvedObject":{"kind":"` + kind + `","name":"` + name + `"},"reason":"` + reason + `",` + leakedMessage + `,` + fields + `}`
}

func ingressItem(name string, hosts ...string) string {
	var rules []string
	for _, host := range hosts {
		rules = append(rules, `{"host":"`+host+`"}`)
	}
	return `{"metadata":{"namespace":"platform","name":"` + name + `"},"spec":{"rules":[` + strings.Join(rules, ",") + `]}}`
}

// newCheckFixture is a healthy copy of g-way next to other objects with similar names and problems of their own.
func newCheckFixture(t *testing.T) (appFixture, *addressServer) {
	t.Helper()
	f := newAppFixture(t)
	server := newAddressServer(t, &f)
	f.deploy(t, "llm-proxy", "", 1, 1)
	f.deploy(t, "llm-proxy-admin", "", 0, 0)
	f.list(t, "pods", healthyGatewayPod, otherPods)
	f.list(t, "events", otherEvents)
	f.list(t, "ingresses", ingressItem("llm-proxy", "ok.example"), ingressItem("llm-proxy-other", "error.example"))
	return f, server
}

const (
	recent = `"lastTimestamp":"2026-01-02T00:00:00Z"`
	crash  = `,"containerStatuses":[{"name":"c","ready":false,"restartCount":3,"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]`
)

var (
	healthyGatewayPod = ownedPod("llm-proxy-5d9f-aaaaa", "llm-proxy-5d9f", "True", `,"containerStatuses":[{"name":"llm-proxy","ready":true,"restartCount":0,"state":{"running":{}}}]`)
	otherPods         = strings.Join([]string{
		ownedPod("llm-proxy-other-5d9f-aaaaa", "llm-proxy-other-5d9f", "False", crash),
		strings.Replace(ownedPod("llm-proxy-mysql-0", "llm-proxy-mysql", "False", crash), "ReplicaSet", "StatefulSet", 1),
		ownedPod("bare", "bare", "False", crash),
		strings.Replace(ownedPod("no-owner", "", "False", crash), `[{"kind":"ReplicaSet","name":""}]`, "[]", 1),
	}, ",")
	otherEvents = strings.Join([]string{
		warningEvent("Pod", "llm-proxy-other-5d9f-aaaaa", "BackOff", recent),
		warningEvent("Pod", "llm-proxy-mysql-0", "BackOff", recent),
		warningEvent("StatefulSet", "llm-proxy", "FailedCreate", recent),
		warningEvent("Deployment", "llm-proxy-other", "FailedCreate", recent),
		warningEvent("ReplicaSet", "llm-proxy-other-5d9f", "FailedCreate", recent),
		strings.Replace(warningEvent("Deployment", "llm-proxy", "Scaled", recent), "Warning", "Normal", 1),
	}, ",")
)

func (f appFixture) check(t *testing.T, args ...string) (cliResult, string) {
	t.Helper()
	res, calls := f.app(t, nil, append([]string{"check", "g-way", "--env-file", f.bEnv}, args...)...)
	for _, text := range []string{res.stdout, res.stderr, calls} {
		if strings.Contains(text, secretMarker) || strings.Contains(text, "SECRET") {
			t.Fatalf("a private value was printed: %s", text)
		}
	}
	return res, calls
}

// findingLines returns one line for each finding, without the kubectl selection in next.
func (f appFixture) findingLines(t *testing.T, r result) string {
	t.Helper()
	var lines string
	kubectl := "kubectl --kubeconfig '" + f.bKubeconfig + "' --context 'ctx-b' -n 'platform' "
	for _, finding := range r.Findings {
		next, ok := strings.CutPrefix(finding.Next, kubectl)
		if !ok {
			t.Fatalf("next %q does not start with %q", finding.Next, kubectl)
		}
		lines += finding.Severity + " " + finding.Code + " " + finding.Object + ": " + finding.Message + " | " + next + "\n"
	}
	return lines
}

func TestAppCheckOfAHealthyCopy(t *testing.T) {
	f, server := newCheckFixture(t)
	res, calls := f.check(t, "--output", "json")
	r, data := decodeResult(t, res)
	want := `{"recipe":"g-way","namespace":"platform","workloads":[{"name":"llm-proxy","ready":1,"wanted":1},{"name":"llm-proxy-admin","ready":0,"wanted":0}],` +
		`"pods":[{"name":"llm-proxy-5d9f-aaaaa","ready":true,"reason":"Running","restarts":0,"lastExit":null}],"events":[],` +
		`"addresses":[{"ingress":"llm-proxy","url":"https://ok.example/health","status":200,"certificateNotAfter":"2027-01-02T00:10:00Z"}]}`
	if res.code != 0 || res.stderr != "" || r.Command != "app check" || !r.OK || len(r.Findings) != 0 || calls != checkCalls || data != want {
		t.Fatalf("exit %d stderr %s calls\n%s\nresult\n%s\nwant data\n%s", res.code, res.stderr, calls, res.stdout, want)
	}
	if got := server.takeRequests(); got != "GET ok.example/health" {
		t.Fatalf("requests\n%s", got)
	}
	res, calls = f.check(t)
	wantText := `target: context ctx-b, server https://b.example:6443
recipe: g-way in platform
workloads:
  llm-proxy: 1 ready, 1 wanted
  llm-proxy-admin: 0 ready, 0 wanted
pods:
  llm-proxy-5d9f-aaaaa: ready, restarts 0
warning events of the last hour:
  none
addresses:
  https://ok.example/health: status 200, certificate ends at 2027-01-02T00:10:00Z
findings:
  none
`
	if res.code != 0 || res.stderr != "" || calls != checkCalls || res.stdout != wantText {
		t.Fatalf("exit %d stderr %s calls\n%s\ntext\n%s", res.code, res.stderr, calls, res.stdout)
	}
}

func TestAppCheckReportsEachProblem(t *testing.T) {
	f, server := newCheckFixture(t)
	f.deploy(t, "llm-proxy", "", 2, 1)
	exit := func(reason, code, finished string) string {
		return `"lastState":{"terminated":{"reason":"` + reason + `","exitCode":` + code + `,"finishedAt":` + finished + `,` + leakedMessage + `}}`
	}
	f.list(t, "pods", otherPods,
		ownedPod("llm-proxy-5d9f-aaaaa", "llm-proxy-5d9f", "False",
			`,"initContainerStatuses":[{"name":"init","ready":true,"restartCount":1,"state":{"terminated":{"reason":"Completed"}},`+exit("Error", "1", "null")+`}]`+
				`,"containerStatuses":[{"name":"api","ready":false,"restartCount":4,"state":{"waiting":{"reason":"CrashLoopBackOff",`+leakedMessage+`}},`+exit("OOMKilled", "137", `"2026-01-02T00:09:00Z"`)+`},`+
				`{"name":"old","ready":true,"restartCount":2,"state":{"running":{}},`+exit("Error", "2", `"2026-01-01T00:00:00Z"`)+`},`+
				`{"name":"lost","ready":true,"restartCount":1,"state":{"running":{}}}]`),
		// Not ready for less than 5 minutes.
		strings.ReplaceAll(ownedPod("llm-proxy-admin-77-bbbbb", "llm-proxy-admin-77", "False", ""), "2026-01-01T00:00:00Z", "2026-01-02T00:09:00Z"))
	f.list(t, "events", otherEvents,
		warningEvent("Pod", "llm-proxy-5d9f-aaaaa", "BackOff", `"count":5,"lastTimestamp":"2026-01-02T00:08:00Z"`),
		warningEvent("Pod", "llm-proxy-5d9f-aaaaa", "Unhealthy", recent),
		warningEvent("Pod", "llm-proxy-5d9f-aaaaa", "BackOff", `"count":2,"lastTimestamp":"2026-01-02T00:09:00Z"`),
		warningEvent("Pod", "llm-proxy-5d9f-gone1", "BackOff", recent),
		warningEvent("ReplicaSet", "llm-proxy-admin-77", "FailedCreate", recent),
		warningEvent("Deployment", "llm-proxy", "Failed", recent))
	f.list(t, "ingresses",
		ingressItem("llm-proxy-admin", "", "*.example", "soon.example", "soon.example", "missing.example"),
		ingressItem("llm-proxy", "error.example", "closed.example", "garbage.example", "expired.example", "name.example", "issuer.example", "redirect.example", "later.example"))

	res, calls := f.check(t, "--output", "json")
	r, data := decodeResult(t, res)
	if res.code != 0 || res.stderr != "" || calls != checkCalls || r.OK {
		t.Fatalf("exit %d stderr %s calls\n%s", res.code, res.stderr, calls)
	}
	wantData := `{"recipe":"g-way","namespace":"platform","workloads":[{"name":"llm-proxy","ready":1,"wanted":2},{"name":"llm-proxy-admin","ready":0,"wanted":0}],` +
		`"pods":[{"name":"llm-proxy-5d9f-aaaaa","ready":false,"reason":"CrashLoopBackOff","restarts":8,"lastExit":{"container":"api","reason":"OOMKilled","exitCode":137,"finishedAt":"2026-01-02T00:09:00Z"}},` +
		`{"name":"llm-proxy-admin-77-bbbbb","ready":false,"reason":"Running","restarts":0,"lastExit":null}],` +
		`"events":[{"object":"pod/llm-proxy-5d9f-aaaaa","reason":"BackOff","count":7,"lastSeen":"2026-01-02T00:09:00Z"},` +
		`{"object":"pod/llm-proxy-5d9f-aaaaa","reason":"Unhealthy","count":1,"lastSeen":"2026-01-02T00:00:00Z"},` +
		`{"object":"replicaset/llm-proxy-admin-77","reason":"FailedCreate","count":1,"lastSeen":"2026-01-02T00:00:00Z"},` +
		`{"object":"deployment/llm-proxy","reason":"Failed","count":1,"lastSeen":"2026-01-02T00:00:00Z"}],` +
		`"addresses":[{"ingress":"llm-proxy","url":"https://error.example/health","status":500,"certificateNotAfter":"2027-01-02T00:10:00Z"},` +
		`{"ingress":"llm-proxy","url":"https://closed.example/health","status":null,"certificateNotAfter":null},` +
		`{"ingress":"llm-proxy","url":"https://garbage.example/health","status":null,"certificateNotAfter":null},` +
		`{"ingress":"llm-proxy","url":"https://expired.example/health","status":null,"certificateNotAfter":"2026-01-02T00:09:59Z"},` +
		`{"ingress":"llm-proxy","url":"https://name.example/health","status":null,"certificateNotAfter":"2027-01-02T00:10:00Z"},` +
		`{"ingress":"llm-proxy","url":"https://issuer.example/health","status":null,"certificateNotAfter":"2027-01-02T00:10:00Z"},` +
		`{"ingress":"llm-proxy","url":"https://redirect.example/health","status":302,"certificateNotAfter":"2027-01-02T00:10:00Z"},` +
		`{"ingress":"llm-proxy","url":"https://later.example/health","status":200,"certificateNotAfter":"2026-01-16T00:10:01Z"},` +
		`{"ingress":"llm-proxy-admin","url":"https://soon.example/","status":200,"certificateNotAfter":"2026-01-16T00:10:00Z"},` +
		`{"ingress":"llm-proxy-admin","url":"https://missing.example/","status":404,"certificateNotAfter":"2027-01-02T00:10:00Z"}]}`
	if data != wantData {
		t.Fatalf("data\n%s\nwant\n%s", data, wantData)
	}
	want := `error replicas-not-ready deployment/platform/llm-proxy: 1 of 2 replicas are ready | get pods -o wide
error pod-not-ready pod/platform/llm-proxy-5d9f-aaaaa: the pod is not ready: CrashLoopBackOff | events --for 'pod/llm-proxy-5d9f-aaaaa'
warning container-restarted pod/platform/llm-proxy-5d9f-aaaaa: the container init restarted, count 1, last exit Error with code 1 | logs 'llm-proxy-5d9f-aaaaa' -c 'init' --previous --tail=50
warning container-restarted pod/platform/llm-proxy-5d9f-aaaaa: the container api restarted, count 4, last exit OOMKilled with code 137 at 2026-01-02T00:09:00Z | logs 'llm-proxy-5d9f-aaaaa' -c 'api' --previous --tail=50
warning container-restarted pod/platform/llm-proxy-5d9f-aaaaa: the container old restarted, count 2, last exit Error with code 2 at 2026-01-01T00:00:00Z | logs 'llm-proxy-5d9f-aaaaa' -c 'old' --previous --tail=50
warning container-restarted pod/platform/llm-proxy-5d9f-aaaaa: the container lost restarted, count 1 | logs 'llm-proxy-5d9f-aaaaa' -c 'lost' --previous --tail=50
warning warning-event pod/platform/llm-proxy-5d9f-aaaaa: warning event BackOff, count 7, last seen 2026-01-02T00:09:00Z | events --for 'pod/llm-proxy-5d9f-aaaaa'
warning warning-event pod/platform/llm-proxy-5d9f-aaaaa: warning event Unhealthy, count 1, last seen 2026-01-02T00:00:00Z | events --for 'pod/llm-proxy-5d9f-aaaaa'
warning warning-event replicaset/platform/llm-proxy-admin-77: warning event FailedCreate, count 1, last seen 2026-01-02T00:00:00Z | events --for 'replicaset/llm-proxy-admin-77'
warning warning-event deployment/platform/llm-proxy: warning event Failed, count 1, last seen 2026-01-02T00:00:00Z | events --for 'deployment/llm-proxy'
error address-failed ingress/platform/llm-proxy: https://error.example/health answered with the status 500 | get ingress 'llm-proxy'
error address-failed ingress/platform/llm-proxy: https://closed.example/health gave no valid answer | get ingress 'llm-proxy'
error address-failed ingress/platform/llm-proxy: https://garbage.example/health gave no valid answer | get ingress 'llm-proxy'
error certificate-invalid ingress/platform/llm-proxy: https://expired.example/health has a certificate that is not valid for this host; it ends at 2026-01-02T00:09:59Z | get ingress 'llm-proxy'
error certificate-invalid ingress/platform/llm-proxy: https://name.example/health has a certificate that is not valid for this host; it ends at 2027-01-02T00:10:00Z | get ingress 'llm-proxy'
error certificate-invalid ingress/platform/llm-proxy: https://issuer.example/health has a certificate that is not valid for this host; it ends at 2027-01-02T00:10:00Z | get ingress 'llm-proxy'
warning certificate-expires ingress/platform/llm-proxy-admin: https://soon.example/ has a certificate that ends at 2026-01-16T00:10:00Z | get ingress 'llm-proxy-admin'
`
	if got := f.findingLines(t, r); got != want {
		t.Fatalf("findings\n%s\nwant\n%s", got, want)
	}
	// One request for each distinct host. The redirect is not followed, and an invalid certificate gets no request.
	wantRequests := `GET error.example/health
GET closed.example/health
GET garbage.example/health
GET redirect.example/health
GET later.example/health
GET soon.example/
GET missing.example/`
	if got := server.takeRequests(); got != wantRequests {
		t.Fatalf("requests\n%s\nwant\n%s", got, wantRequests)
	}

	res, calls = f.check(t)
	wantText := `target: context ctx-b, server https://b.example:6443
recipe: g-way in platform
workloads:
  llm-proxy: 1 ready, 2 wanted
  llm-proxy-admin: 0 ready, 0 wanted
pods:
  llm-proxy-5d9f-aaaaa: not ready, CrashLoopBackOff, restarts 8, container api last exit OOMKilled with code 137 at 2026-01-02T00:09:00Z
  llm-proxy-admin-77-bbbbb: not ready, Running, restarts 0
warning events of the last hour:
  pod/llm-proxy-5d9f-aaaaa: BackOff, count 7, last seen 2026-01-02T00:09:00Z
  pod/llm-proxy-5d9f-aaaaa: Unhealthy, count 1, last seen 2026-01-02T00:00:00Z
  replicaset/llm-proxy-admin-77: FailedCreate, count 1, last seen 2026-01-02T00:00:00Z
  deployment/llm-proxy: Failed, count 1, last seen 2026-01-02T00:00:00Z
addresses:
  https://error.example/health: status 500, certificate ends at 2027-01-02T00:10:00Z
  https://closed.example/health: no valid answer
  https://garbage.example/health: no valid answer
  https://expired.example/health: no valid answer, certificate ends at 2026-01-02T00:09:59Z
  https://name.example/health: no valid answer, certificate ends at 2027-01-02T00:10:00Z
  https://issuer.example/health: no valid answer, certificate ends at 2027-01-02T00:10:00Z
  https://redirect.example/health: status 302, certificate ends at 2027-01-02T00:10:00Z
  https://later.example/health: status 200, certificate ends at 2026-01-16T00:10:01Z
  https://soon.example/: status 200, certificate ends at 2026-01-16T00:10:00Z
  https://missing.example/: status 404, certificate ends at 2027-01-02T00:10:00Z
findings:
`
	for _, finding := range r.Findings {
		wantText += "  " + finding.Severity + " " + finding.Code + " " + finding.Object + ": " + finding.Message + "\n    next: " + finding.Next + "\n"
	}
	if res.code != 0 || res.stderr != "" || calls != checkCalls || res.stdout != wantText {
		t.Fatalf("exit %d stderr %s calls\n%s\ntext\n%s\nwant\n%s", res.code, res.stderr, calls, res.stdout, wantText)
	}
}

// The clock of the child process is fixed at 2026-01-02T00:10:00Z, so the limit is 2026-01-01T23:10:00Z.
func TestAppCheckUsesTheLatestTimeOfAnEvent(t *testing.T) {
	const old, limit, inside = `"2026-01-01T00:00:00Z"`, `"2026-01-01T23:10:00Z"`, `"2026-01-01T23:10:01Z"`
	f, _ := newCheckFixture(t)
	for _, tc := range []struct {
		name, fields string
		count        string // empty when the event is too old
	}{
		{"at the limit", `"lastTimestamp":` + limit, ""},
		{"lastTimestamp", `"count":3,"lastTimestamp":` + inside, "3"},
		{"eventTime", `"lastTimestamp":null,"eventTime":"2026-01-01T23:10:01.000000Z"`, "1"},
		{"series", `"lastTimestamp":` + old + `,"eventTime":` + old + `,"series":{"count":9,"lastObservedTime":` + inside + `}`, "9"},
		{"creationTimestamp", `"metadata":{"creationTimestamp":` + inside + `}`, "1"},
		{"no time", `"lastTimestamp":null`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f.list(t, "events", warningEvent("Deployment", "llm-proxy", "Failed", tc.fields))
			res, _ := f.check(t, "--output", "json")
			r, data := decodeResult(t, res)
			want := `"events":[]`
			if tc.count != "" {
				want = `"events":[{"object":"deployment/llm-proxy","reason":"Failed","count":` + tc.count + `,"lastSeen":"2026-01-01T23:10:01Z"}]`
			}
			if res.code != 0 || !r.OK || !strings.Contains(data, want) || (len(r.Findings) == 1) != (tc.count != "") {
				t.Fatalf("want %s, exit %d result %s", want, res.code, res.stdout)
			}
		})
	}
}

func TestAppCheckReadsNoIngressWithoutChecks(t *testing.T) {
	f, server := newCheckFixture(t)
	f.deploy(t, "cloudroom", "", 1, 1)
	res, calls := f.app(t, nil, "check", "cloudroom", "--env-file", f.bEnv, "--namespace", "copy", "--output", "json")
	r, data := decodeResult(t, res)
	want := "ctx-b -n copy get deployment/cloudroom -o json\nctx-b -n copy get pods -o json\nctx-b -n copy get events -o json\n"
	if res.code != 0 || !r.OK || calls != want || data != `{"recipe":"cloudroom","namespace":"copy","workloads":[{"name":"cloudroom","ready":1,"wanted":1}],"pods":[],"events":[],"addresses":[]}` {
		t.Fatalf("exit %d stdout %s calls\n%s", res.code, res.stdout, calls)
	}
	if got := server.takeRequests(); got != "" {
		t.Fatalf("requests\n%s", got)
	}
}

func TestAppCheckRefusesAnUnreadableState(t *testing.T) {
	for _, tc := range []struct{ kind, content, message string }{
		{"llm-proxy-admin", "", "deployment llm-proxy-admin could not be read"},
		{"pods", "", "pods could not be read"},
		{"events", "", "events could not be read"},
		{"events", `{"items":[{"count":"` + secretMarker + `"}]}`, "no valid answer"},
		{"ingresses", "", "ingresses could not be read"},
	} {
		t.Run(tc.kind+" "+tc.message, func(t *testing.T) {
			f, server := newCheckFixture(t)
			if path := filepath.Join(f.state, tc.kind); tc.content != "" {
				writeFile(t, path, tc.content, 0600)
			} else if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			res, _ := f.check(t, "--output", "json")
			r, data := decodeResult(t, res)
			if res.code != 1 || data != "null" || len(r.Findings) != 1 || r.Findings[0].Code != "read-failed" || !strings.Contains(r.Findings[0].Message, tc.message) {
				t.Fatalf("exit %d stdout %s", res.code, res.stdout)
			}
			if got := server.takeRequests(); got != "" {
				t.Fatalf("requests\n%s", got)
			}
			res, _ = f.check(t)
			if res.code != 1 || res.stdout != "" || !strings.Contains(res.stderr, tc.message) {
				t.Fatalf("text: exit %d stdout %s stderr %s", res.code, res.stdout, res.stderr)
			}
		})
	}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestAddressRequestIsBoundedAndEndsOnAnInterrupt(t *testing.T) {
	old := addressTransport
	t.Cleanup(func() { addressTransport = old })
	ctx, interrupt := context.WithCancel(context.Background())
	defer interrupt()
	var deadline time.Time
	addressTransport = roundTrip(func(req *http.Request) (*http.Response, error) {
		deadline, _ = req.Context().Deadline()
		return nil, context.DeadlineExceeded
	})
	var codes []string
	add := func(_, code, _ string) { codes = append(codes, code) }
	address := addressCheck{URL: "https://ok.example/"}
	if err := address.request(ctx, add); err != nil || !slices.Equal(codes, []string{"address-failed"}) {
		t.Fatalf("timeout: got %v and %q", err, codes)
	}
	if left := time.Until(deadline); left <= 0 || left > addressTimeout {
		t.Fatalf("the request has the deadline %v", deadline)
	}
	addressTransport = roundTrip(func(req *http.Request) (*http.Response, error) {
		interrupt()
		return nil, req.Context().Err()
	})
	if err := address.request(ctx, add); !errors.Is(err, context.Canceled) || len(codes) != 1 {
		t.Fatalf("interrupt: got %v and %q", err, codes)
	}
}
