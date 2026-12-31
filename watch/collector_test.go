package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"go/parser"
	"go/token"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

var testStart = time.Date(2026, 1, 2, 3, 4, 5, 500_000_000, time.UTC)

// testCluster is a stub of the Kubernetes API with one page for each pod.
type testCluster struct {
	pods     []string
	log      string
	failing  bool
	requests []string
}

func (s *testCluster) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.requests = append(s.requests, r.URL.Path+"?"+r.URL.RawQuery)
	if s.failing || r.Header.Get("Authorization") != "Bearer test-token" {
		http.Error(w, "denied", http.StatusForbidden)
		return
	}
	switch r.URL.Path {
	case "/api/v1/pods":
		page := 0
		_, _ = fmt.Sscan(r.URL.Query().Get("continue"), &page)
		next := ""
		if page+1 < len(s.pods) {
			next = fmt.Sprint(page + 1)
		}
		_, _ = fmt.Fprintf(w, `{"metadata":{"continue":"%s"},"items":[%s]}`, next, s.pods[page])
	case "/api/v1/namespaces/kube-system/pods/coredns-abc12-x1/log":
		_, _ = io.WriteString(w, s.log)
	default:
		http.NotFound(w, r)
	}
}

// podJSON builds a pod. The owner is <kind>/<name>, or empty.
func podJSON(namespace, name, owner, node, phase string, addresses ...string) string {
	metadata := map[string]any{"namespace": namespace, "name": name,
		"labels": map[string]string{"pod-template-hash": "abc12", "k8s-app": strings.Split(name, "-")[0]}}
	if name == "coredns-abc12-x1" {
		metadata["labels"] = map[string]string{"pod-template-hash": "abc12", "k8s-app": "kube-dns"}
	}
	if kind, ownerName, ok := strings.Cut(owner, "/"); ok {
		metadata["ownerReferences"] = []map[string]any{{"kind": kind, "name": ownerName, "controller": true}}
	}
	ips := []map[string]string{}
	for _, address := range addresses {
		ips = append(ips, map[string]string{"ip": address})
	}
	hosts := map[string]string{"node-a": "192.168.50.1", "node-b": "192.168.50.2"}
	data, _ := json.Marshal(map[string]any{
		"metadata": metadata,
		"spec":     map[string]any{"nodeName": node},
		"status": map[string]any{"phase": phase, "podIPs": ips, "startTime": "2026-01-01T00:00:00Z",
			"hostIP": hosts[node], "hostIPs": []map[string]string{{"ip": hosts[node]}}},
	})
	return string(data)
}

func testPods() []string {
	return []string{
		podJSON("shop", "web-abc12-x1", "ReplicaSet/web-abc12", "node-a", "Running", "10.42.0.5", "2001:db8:42::5"),
		podJSON("shop", "db-0", "StatefulSet/db", "node-b", "Running", "10.42.1.7"),
		podJSON("shop", "cache-0", "StatefulSet/cache", "node-a", "Running", "10.42.0.6"),
		podJSON("kube-system", "coredns-abc12-x1", "ReplicaSet/coredns-abc12", "node-a", "Running", "10.42.0.2"),
	}
}

func testCollector(t *testing.T, node string, pods ...string) (*collector, *testCluster) {
	t.Helper()
	cluster := &testCluster{pods: pods}
	server := httptest.NewServer(cluster)
	t.Cleanup(server.Close)
	tokenFile := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tokenFile, []byte("test-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return newCollector(node, &api{url: server.URL, tokenFile: tokenFile, client: server.Client()}, testStart), cluster
}

// cycle runs one read of a table with these lines.
func cycle(t *testing.T, c *collector, lines ...string) {
	t.Helper()
	table := filepath.Join(t.TempDir(), "table")
	if err := os.WriteFile(table, []byte(strings.Join(lines, "")), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := c.cycle(table, c.now.Add(interval)); err != nil {
		t.Fatal(err)
	}
}

// page returns the lines of the metrics with a value above zero, without the time of creation.
func page(t *testing.T, c *collector) string {
	t.Helper()
	response := httptest.NewRecorder()
	c.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	var lines []string
	for _, line := range strings.Split(response.Body.String(), "\n") {
		if strings.Contains(line, "_total{") && !strings.HasSuffix(line, " 0") {
			lines = append(lines, strings.TrimPrefix(line, "watch_"))
		}
	}
	return strings.Join(lines, "\n")
}

func want(t *testing.T, c *collector, lines ...string) {
	t.Helper()
	if got := page(t, c); got != strings.Join(lines, "\n") {
		t.Errorf("got:\n%s\nwant:\n%s", got, strings.Join(lines, "\n"))
	}
}

// Lines of /proc/net/nf_conntrack. The first pair of numbers is the traffic of the client, the second that of the server.
const (
	// A pod of node-a reaches a pod of node-b through a Service. Node-b sees the address of the pod.
	serviceLine  = "ipv4     2 tcp      6 86390 ESTABLISHED src=10.42.0.5 dst=10.43.0.9 sport=40000 dport=80 packets=3 bytes=%d src=10.42.1.7 dst=10.42.0.5 sport=5432 dport=40000 packets=2 bytes=%d [ASSURED] mark=0 zone=0 use=2\n"
	directLine   = "ipv4     2 tcp      6 86390 ESTABLISHED src=10.42.0.5 dst=10.42.1.7 sport=40000 dport=5432 packets=3 bytes=%d src=10.42.1.7 dst=10.42.0.5 sport=5432 dport=40000 packets=2 bytes=%d [ASSURED] mark=0 zone=0 use=2\n"
	sameNodeLine = "ipv4     2 tcp      6 86390 ESTABLISHED src=10.42.0.5 dst=10.43.0.8 sport=40001 dport=6379 packets=3 bytes=10 src=10.42.0.6 dst=10.42.0.5 sport=6379 dport=40001 packets=2 bytes=20 [ASSURED] mark=0 zone=0 use=2\n"
	internetLine = "ipv4     2 tcp      6 110 TIME_WAIT src=10.42.0.5 dst=203.0.113.9 sport=40002 dport=443 packets=9 bytes=%d src=203.0.113.9 dst=192.168.50.1 sport=443 dport=61000 packets=8 bytes=%d [ASSURED] mark=0 zone=0 use=2\n"
	ipv6Line     = "ipv6     10 udp      17 25 src=2001:0db8:0042:0000:0000:0000:0000:0005 dst=2001:0db8:0000:0000:0000:0000:0000:0009 sport=40003 dport=443 packets=1 bytes=7 src=2001:0db8:0000:0000:0000:0000:0000:0009 dst=2001:0db8:0042:0000:0000:0000:0000:0005 sport=443 dport=40003 packets=1 bytes=8 mark=0 zone=0 use=2\n"
	unansweredV4 = "ipv4     2 tcp      6 100 SYN_SENT src=10.42.0.5 dst=198.51.100.7 sport=40004 dport=25 packets=1 bytes=60 [UNREPLIED] src=198.51.100.7 dst=192.168.50.1 sport=25 dport=40004 packets=0 bytes=0 mark=0 zone=0 use=2\n"
	answeredV4   = "ipv4     2 tcp      6 100 ESTABLISHED src=10.42.0.5 dst=198.51.100.7 sport=40004 dport=25 packets=2 bytes=120 src=198.51.100.7 dst=192.168.50.1 sport=25 dport=40004 packets=1 bytes=60 mark=0 zone=0 use=2\n"
	icmpLine     = "ipv4     2 icmp     1 29 src=10.42.0.5 dst=203.0.113.9 type=8 code=0 id=1 packets=1 bytes=84 src=203.0.113.9 dst=10.42.0.5 type=0 code=0 id=1 packets=1 bytes=84 mark=0 zone=0 use=2\n"
)

func TestTrafficOnBothNodes(t *testing.T) {
	t.Run("node of the client", func(t *testing.T) {
		c, _ := testCollector(t, "node-a", testPods()...)
		cycle(t, c)
		cycle(t, c, fmt.Sprintf(serviceLine, 100, 200), icmpLine)
		cycle(t, c, fmt.Sprintf(serviceLine, 150, 1200), icmpLine)
		want(t, c,
			`connections_total{workload="shop/web",direction="outgoing",target="shop/db",port="5432"} 1`,
			`sent_bytes_total{workload="shop/web",direction="outgoing",target="shop/db",port="5432"} 150`,
			`received_bytes_total{workload="shop/web",direction="outgoing",target="shop/db",port="5432"} 1200`)
	})
	t.Run("node of the server", func(t *testing.T) {
		c, _ := testCollector(t, "node-b", testPods()...)
		cycle(t, c)
		cycle(t, c, fmt.Sprintf(directLine, 150, 1200))
		want(t, c,
			`connections_total{workload="shop/db",direction="incoming",target="shop/web",port="5432"} 1`,
			`sent_bytes_total{workload="shop/db",direction="incoming",target="shop/web",port="5432"} 1200`,
			`received_bytes_total{workload="shop/db",direction="incoming",target="shop/web",port="5432"} 150`)
	})
	t.Run("one node for both pods", func(t *testing.T) {
		c, _ := testCollector(t, "node-a", testPods()...)
		cycle(t, c)
		cycle(t, c, sameNodeLine)
		want(t, c,
			`connections_total{workload="shop/web",direction="outgoing",target="shop/cache",port="6379"} 1`,
			`connections_total{workload="shop/cache",direction="incoming",target="shop/web",port="6379"} 1`,
			`sent_bytes_total{workload="shop/web",direction="outgoing",target="shop/cache",port="6379"} 10`,
			`sent_bytes_total{workload="shop/cache",direction="incoming",target="shop/web",port="6379"} 20`,
			`received_bytes_total{workload="shop/web",direction="outgoing",target="shop/cache",port="6379"} 20`,
			`received_bytes_total{workload="shop/cache",direction="incoming",target="shop/web",port="6379"} 10`)
	})
}

func TestInternetAndIPv6(t *testing.T) {
	c, _ := testCollector(t, "node-a", testPods()...)
	cycle(t, c)
	// The internet connection starts and ends between two reads. The kernel still shows it in the state TIME_WAIT.
	cycle(t, c, fmt.Sprintf(internetLine, 900, 8000), ipv6Line)
	cycle(t, c)
	cycle(t, c)
	want(t, c,
		`connections_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 1`,
		`connections_total{workload="shop/web",direction="outgoing",target="2001:db8::9",port="443"} 1`,
		`sent_bytes_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 900`,
		`sent_bytes_total{workload="shop/web",direction="outgoing",target="2001:db8::9",port="443"} 7`,
		`received_bytes_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 8000`,
		`received_bytes_total{workload="shop/web",direction="outgoing",target="2001:db8::9",port="443"} 8`)
}

func TestConnectionsFromBeforeTheStartCountOnlyNewBytes(t *testing.T) {
	c, _ := testCollector(t, "node-a", testPods()...)
	cycle(t, c, fmt.Sprintf(serviceLine, 1000, 2000))
	want(t, c)
	// One read without the line is no end, because the kernel can leave a line out.
	cycle(t, c)
	cycle(t, c, fmt.Sprintf(serviceLine, 1001, 2002))
	want(t, c,
		`sent_bytes_total{workload="shop/web",direction="outgoing",target="shop/db",port="5432"} 1`,
		`received_bytes_total{workload="shop/web",direction="outgoing",target="shop/db",port="5432"} 2`)
}

func TestReusedTupleIsANewConnection(t *testing.T) {
	withoutCounters := "ipv4 2 tcp 6 100 ESTABLISHED src=10.42.0.5 dst=203.0.113.9 sport=40002 dport=443 src=203.0.113.9 dst=192.168.50.1 sport=443 dport=61000 [ASSURED] mark=0 use=2\n"
	c, _ := testCollector(t, "node-a", testPods()...)
	cycle(t, c)
	cycle(t, c, withoutCounters)
	cycle(t, c, fmt.Sprintf(internetLine, 900, 8000)) // the byte counters are on now
	cycle(t, c, fmt.Sprintf(internetLine, 100, 9000)) // the bytes of the client fall
	want(t, c,
		`connections_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 3`,
		`sent_bytes_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 1000`,
		`received_bytes_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 17000`)
}

func TestUnansweredConnections(t *testing.T) {
	line := `unanswered_connections_total{workload="shop/web",direction="outgoing",target="198.51.100.7",port="25"} `
	for _, test := range []struct {
		name  string
		reads []string
		count string
	}{
		{"still open", []string{unansweredV4, unansweredV4}, ""},
		{"answered later", []string{unansweredV4, answeredV4, "", ""}, ""},
		{"ended", []string{unansweredV4, "", ""}, "1"},
		{"reused while open", []string{unansweredV4, strings.Replace(unansweredV4, "bytes=60", "bytes=40", 1)}, "1"},
		{"reused after an answer", []string{answeredV4, unansweredV4, "", ""}, "1"},
	} {
		t.Run(test.name, func(t *testing.T) {
			c, _ := testCollector(t, "node-a", testPods()...)
			cycle(t, c)
			for _, read := range test.reads {
				cycle(t, c, read)
			}
			got := page(t, c)
			if (test.count == "") == strings.Contains(got, "unanswered_") || !strings.Contains(got, line+test.count) && test.count != "" {
				t.Errorf("want %q unanswered connections, got:\n%s", test.count, got)
			}
		})
	}
}

func TestTargetNames(t *testing.T) {
	c, _ := testCollector(t, "node-a", testPods()...)
	if err := c.readPods(); err != nil {
		t.Fatal(err)
	}
	for address, name := range map[string]string{
		"10.42.1.7":    "shop/db",
		"192.168.50.2": "node",
		"10.42.1.99":   "internal", // a deleted pod
		"100.64.0.1":   "internal",
		"127.0.0.1":    "internal",
		"169.254.1.1":  "internal",
		"224.0.0.251":  "internal",
		"fd00::1":      "internal",
		"203.0.113.9":  "203.0.113.9",
	} {
		key, _, _, err := parseConnection([]byte(fmt.Sprintf("ipv4 2 udp 17 1 src=%s dst=10.42.0.5 sport=1 dport=2 src=10.42.0.5 dst=%s sport=2 dport=1", address, address)))
		if err != nil {
			t.Fatal(err)
		}
		if got := c.target(key.source); got != name {
			t.Errorf("%s: got %s, want %s", address, got, name)
		}
	}
}

func TestWorkloadNames(t *testing.T) {
	for owner, name := range map[string]string{
		"ReplicaSet/web-abc12":  "shop/web",
		"ReplicaSet/web-other":  "shop/web-other",
		"StatefulSet/db":        "shop/db",
		"DaemonSet/agent":       "shop/agent",
		"Job/backup-29000000":   "shop/backup",
		"Job/migrate":           "shop/migrate",
		"EphemeralRunner/r-x7k": "shop/EphemeralRunner",
		"":                      "shop/the-pod",
		// The creator of a pod chooses these texts.
		"Evil\"} 1/x":       "shop/other",
		"Evil\\/x":          "shop/other",
		"Evil\nx/x":         "shop/other",
		"StatefulSet/a\"b":  "shop/other",
		"DaemonSet/a\\":     "shop/other",
		"Job/a\nb":          "shop/other",
		"ReplicaSet/a\n":    "shop/other",
		"StatefulSet/":      "shop/other",
		"StatefulSet/a.b_c": "shop/a.b_c",
	} {
		var item podItem
		if err := json.Unmarshal([]byte(podJSON("shop", "the-pod", owner, "node-a", "Running")), &item); err != nil {
			t.Fatal(err)
		}
		if got := item.workload(); got != name {
			t.Errorf("%s: got %s, want %s", owner, got, name)
		}
	}
	var item podItem
	owners := `{"metadata":{"namespace":"shop","name":"x","ownerReferences":[{"kind":"Custom","name":"a"},{"kind":"DaemonSet","name":"b","controller":true}]}}`
	if err := json.Unmarshal([]byte(owners), &item); err != nil || item.workload() != "shop/b" {
		t.Errorf("the controller does not win: %s, %v", item.workload(), err)
	}
}

func TestPodsThatShareAnAddress(t *testing.T) {
	finished := podJSON("shop", "old", "Job/old-1", "node-a", "Succeeded", "10.42.0.5")
	newer := strings.Replace(podJSON("shop", "new", "Job/new-1", "node-a", "Failed", "10.42.0.5"), "2026-01-01", "2026-01-02", 1)
	running := podJSON("shop", "db-0", "StatefulSet/db", "node-a", "Running", "10.42.0.5")
	hostNetwork := strings.Replace(podJSON("shop", "agent-1", "DaemonSet/agent", "node-a", "Running", "10.42.0.5"),
		`"nodeName"`, `"hostNetwork":true,"nodeName"`, 1)
	for name, test := range map[string]struct {
		pods []string
		want string
	}{
		"running first":    {[]string{running, newer}, "shop/db"},
		"running last":     {[]string{newer, running, hostNetwork}, "shop/db"},
		"two finished":     {[]string{newer, finished}, "shop/new"},
		"two finished, up": {[]string{finished, newer}, "shop/new"},
	} {
		c, _ := testCollector(t, "node-a", test.pods...)
		cycle(t, c)
		cycle(t, c, fmt.Sprintf(internetLine, 1, 1))
		if got := page(t, c); !strings.Contains(got, `connections_total{workload="`+test.want+`"`) {
			t.Errorf("%s: want %s, got:\n%s", name, test.want, got)
		}
	}
}

func TestPodMissingInTheListCountsLater(t *testing.T) {
	c, cluster := testCollector(t, "node-a", testPods()[1:]...)
	cycle(t, c)
	cycle(t, c, fmt.Sprintf(internetLine, 900, 8000))
	want(t, c)
	cluster.pods = testPods()
	cycle(t, c, fmt.Sprintf(internetLine, 900, 8000))
	if got := page(t, c); !strings.Contains(got, `connections_total{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"} 1`) {
		t.Errorf("the connection is missing:\n%s", got)
	}
}

func TestPodThatIsListedAfterItsConnection(t *testing.T) {
	all := testPods()
	web, db, cache := all[0], all[1], all[2]
	line := func(sent, received int) string { return fmt.Sprintf(serviceLine, sent, received) }
	sameNode := func(sent, received int) string {
		return strings.Replace(strings.Replace(sameNodeLine, "bytes=10", fmt.Sprintf("bytes=%d", sent), 1),
			"bytes=20", fmt.Sprintf("bytes=%d", received), 1)
	}
	type read struct {
		pods []string
		line string
	}
	outgoing := func(name, target, port string, value int) string {
		return fmt.Sprintf(`%s_total{workload="shop/web",direction="outgoing",target="%s",port="%s"} %d`, name, target, port, value)
	}
	incoming := func(name string, value int) string {
		return fmt.Sprintf(`%s_total{workload="shop/cache",direction="incoming",target="shop/web",port="6379"} %d`, name, value)
	}
	for name, test := range map[string]struct {
		reads []read // The first one is the start of the collector.
		want  []string
	}{
		"the own pod is late": {
			[]read{{[]string{web}, ""}, {[]string{web}, sameNode(10, 20)}, {[]string{web}, sameNode(11, 22)},
				{[]string{web, cache}, sameNode(12, 24)}, {[]string{web, cache}, sameNode(13, 26)}},
			[]string{outgoing("connections", "internal", "6379", 1), incoming("connections", 1),
				outgoing("sent_bytes", "internal", "6379", 13), incoming("sent_bytes", 26),
				outgoing("received_bytes", "internal", "6379", 26), incoming("received_bytes", 13)},
		},
		"the own pod is late for a connection from before the start": {
			[]read{{[]string{web}, sameNode(10, 20)}, {[]string{web}, sameNode(11, 22)},
				{[]string{web, cache}, sameNode(13, 25)}, {[]string{web, cache}, sameNode(14, 27)}},
			[]string{outgoing("sent_bytes", "internal", "6379", 4), incoming("sent_bytes", 5),
				outgoing("received_bytes", "internal", "6379", 7), incoming("received_bytes", 3)},
		},
		"both pods are late for a connection from before the start": {
			[]read{{[]string{db}, sameNode(10, 20)}, {[]string{web, cache}, sameNode(13, 25)}},
			[]string{outgoing("sent_bytes", "shop/cache", "6379", 3), incoming("sent_bytes", 5),
				outgoing("received_bytes", "shop/cache", "6379", 5), incoming("received_bytes", 3)},
		},
		"the peer waits for one read": {
			[]read{{[]string{web}, ""}, {[]string{web}, line(100, 200)}},
			nil,
		},
		"the peer is listed in the next read": {
			[]read{{[]string{web}, ""}, {[]string{web}, line(100, 200)}, {[]string{web, db}, line(150, 1200)}},
			[]string{outgoing("connections", "shop/db", "5432", 1), outgoing("sent_bytes", "shop/db", "5432", 150),
				outgoing("received_bytes", "shop/db", "5432", 1200)},
		},
		"the peer of a connection from before the start is listed in the next read": {
			[]read{{[]string{web}, line(100, 200)}, {[]string{web, db}, line(150, 1200)}},
			[]string{outgoing("sent_bytes", "shop/db", "5432", 50), outgoing("received_bytes", "shop/db", "5432", 1000)},
		},
		"the peer stays unknown": {
			[]read{{[]string{web}, ""}, {[]string{web}, line(100, 200)}, {[]string{web}, line(150, 1200)}, {[]string{web, db}, line(151, 1201)}},
			[]string{outgoing("connections", "internal", "5432", 1), outgoing("sent_bytes", "internal", "5432", 151),
				outgoing("received_bytes", "internal", "5432", 1201)},
		},
		"the connection and its pod disappear during the wait": {
			[]read{{[]string{web}, ""}, {[]string{web}, line(100, 200)}, {[]string{cache}, ""}, {[]string{cache}, ""}, {[]string{cache}, ""}},
			[]string{outgoing("connections", "internal", "5432", 1), outgoing("sent_bytes", "internal", "5432", 100),
				outgoing("received_bytes", "internal", "5432", 200)},
		},
		"an unanswered connection disappears during the wait": {
			[]read{{[]string{web}, ""}, {[]string{web}, strings.Replace(line(60, 0), "src=10.42.1.7", "[UNREPLIED] src=10.42.1.7", 1)},
				{[]string{web}, ""}, {[]string{web}, ""}},
			[]string{outgoing("connections", "internal", "5432", 1), outgoing("unanswered_connections", "internal", "5432", 1),
				outgoing("sent_bytes", "internal", "5432", 60)},
		},
		"a new connection takes the tuple during the wait": {
			[]read{{[]string{web}, ""}, {[]string{web}, line(100, 200)}, {[]string{web, db}, line(5, 7)}},
			[]string{outgoing("connections", "shop/db", "5432", 2), outgoing("sent_bytes", "shop/db", "5432", 105),
				outgoing("received_bytes", "shop/db", "5432", 207)},
		},
	} {
		t.Run(name, func(t *testing.T) {
			c, cluster := testCollector(t, "node-a")
			for _, read := range test.reads {
				cluster.pods = read.pods
				cycle(t, c, read.line)
			}
			want(t, c, test.want...)
		})
	}
}

func TestPodPagesUseOneConnection(t *testing.T) {
	var opened, requests atomic.Int32
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1); r.URL.Query().Get("limit") != "10" {
			t.Errorf("unexpected request: %s", r.URL)
		}
		next := map[string]string{"": "1", "1": "2"}[r.URL.Query().Get("continue")]
		_, _ = fmt.Fprintf(w, `{"metadata":{"continue":"%s"},"items":[]}`, next)
		w.(http.Flusher).Flush()
		_, _ = io.WriteString(w, strings.Repeat("\n", 64<<10)) // The decoder stops before this rest.
	}))
	server.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			opened.Add(1)
		}
	}
	server.Start()
	t.Cleanup(server.Close)
	c, _ := testCollector(t, "node-a")
	c.api.url, c.api.client = server.URL, server.Client()
	if err := c.readPods(); err != nil {
		t.Fatal(err)
	}
	if requests.Load() != 3 || opened.Load() != 1 {
		t.Errorf("%d connections for %d requests", opened.Load(), requests.Load())
	}
}

func TestTargetLimitAndGrowingCounters(t *testing.T) {
	c, _ := testCollector(t, "node-a", testPods()...)
	cycle(t, c)
	line := func(i int) string {
		return strings.ReplaceAll(fmt.Sprintf(internetLine, 1, 1), "203.0.113.9", fmt.Sprintf("198.51.%d.%d", 100+i/200, i%200+1))
	}
	last := map[string]uint64{}
	for first := 0; first < 900; first += 150 {
		var lines []string
		for i := first; i < first+150; i++ {
			lines = append(lines, line(i))
		}
		lines = append(lines, line(0), sameNodeLine) // a known target, and another workload and direction
		cycle(t, c, lines...)
		current := map[string]uint64{}
		for _, s := range c.flows.all {
			for index, value := range s.values {
				current[fmt.Sprint(index, s.labels)] = value
			}
		}
		for name, value := range last {
			if current[name] < value {
				t.Fatalf("%s went down from %d to %d", name, value, current[name])
			}
		}
		last = current
	}
	outgoing := c.flows.groups[`workload="shop/web",direction="outgoing"`]
	if len(outgoing) != groupLimit+1 {
		t.Errorf("%d targets, want %d and other", len(outgoing), groupLimit)
	}
	if got := outgoing[`target="other",port="other"`].values[connections]; got != 900+1-200 {
		t.Errorf("%d other connections", got)
	}
	if got := page(t, c); !strings.Contains(got, `connections_total{workload="shop/cache",direction="incoming",target="shop/web",port="6379"} 1`) {
		t.Errorf("the limit of one workload affects another one:\n%s", got)
	}
}

func TestDomainLimit(t *testing.T) {
	c, cluster := testCollector(t, "node-a", testPods()...)
	log := "2026-01-02T03:04:06Z [INFO] 10.42.0.5:1 - 1 \"A IN bad!name. udp 41 false 512\" NOERROR qr 1 0.1s\n"
	for i := range 300 {
		log += fmt.Sprintf("2026-01-02T03:04:06Z [INFO] 10.42.0.5:1 - 1 \"A IN d%d.example.org. udp 41 false 512\" NOERROR qr 1 0.1s\n", i)
	}
	cluster.log = log
	cycle(t, c)
	domains := c.queries.groups[`workload="shop/web"`]
	if len(domains) != groupLimit+1 || domains[`domain="other"`].values[connections] != 101 {
		t.Errorf("%d domains, other: %+v", len(domains), domains[`domain="other"`])
	}
}

func TestQueriesCountOnceForTheRightWorkload(t *testing.T) {
	c, cluster := testCollector(t, "node-a", testPods()...)
	query := ` "A IN example.org. udp 41 false 4096" NOERROR qr,rd,ra 68 0.037s` + "\n"
	first := "2026-01-02T03:04:05.4Z [INFO] 10.42.0.5:50759 - 1" + query + // before the start
		"2026-01-02T03:04:05.6Z [INFO] 10.42.0.5:50759 - 2" + query +
		"2026-01-02T03:04:05.6Z [INFO] 10.42.1.7:50759 - 3" + query +
		"2026-01-02T03:04:05.61Z [INFO] [2001:db8:42::5]:50759 - 4" + query +
		"2026-01-02T03:04:05.62Z [INFO] 10.42.0.99:50759 - 5" + query + // no known pod
		"2026-01-02T03:04:05.7Z [ERROR] plugin/errors: 2 example.org. A: read udp 10.42.0.5:1->192.0.2.1:53: i/o timeout\n" +
		"2026-01-02T03:04:05.8Z [INFO] plugin/reload: Running configuration\n" +
		"no time\n" +
		"2026-01-02T03:04:05.9Z " + strings.Repeat("x", 20<<10) + "\n"
	cluster.log = first
	cycle(t, c)
	want(t, c,
		`dns_queries_total{workload="shop/web",domain="example.org"} 2`,
		`dns_queries_total{workload="shop/db",domain="example.org"} 1`)
	// The API repeats lines of the same second. The last line has no end yet, so the next read counts it.
	open := "2026-01-02T03:04:06Z [INFO] 10.42.1.7:50759 - 6" + query
	cluster.log = first + strings.TrimSuffix(open, "\n")
	cycle(t, c)
	cluster.log = first + open
	cycle(t, c)
	cycle(t, c)
	want(t, c,
		`dns_queries_total{workload="shop/web",domain="example.org"} 2`,
		`dns_queries_total{workload="shop/db",domain="example.org"} 2`)
	if got := cluster.requests[len(testPods())]; !strings.Contains(got, "sinceTime=2026-01-02T03%3A04%3A05.5Z&timestamps=true") {
		t.Errorf("unexpected request: %s", got)
	}
}

func TestQueryOfAPodThatIsListedLaterCountsOnce(t *testing.T) {
	c, cluster := testCollector(t, "node-a", testPods()[1:]...)
	// The first read runs at 03:04:35.5.
	cluster.log = `2026-01-02T03:04:10Z [INFO] 10.42.0.5:1 - 1 "A IN old.example.org. udp 41 false 512" NOERROR qr 1 0.1s` + "\n" +
		`2026-01-02T03:04:34Z [INFO] 10.42.0.5:1 - 2 "A IN new.example.org. udp 41 false 512" NOERROR qr 1 0.1s` + "\n"
	cycle(t, c)
	want(t, c)
	cluster.pods = []string{"{"} // The list read fails, so the old list stays in use.
	cycle(t, c)
	want(t, c)
	cluster.pods = testPods()
	for range 2 {
		cycle(t, c)
		want(t, c, `dns_queries_total{workload="shop/web",domain="new.example.org"} 1`)
	}
}

func TestQueryLogOfAnotherNodeIsNotRead(t *testing.T) {
	c, cluster := testCollector(t, "node-b", testPods()...)
	cycle(t, c)
	for _, request := range cluster.requests {
		if strings.Contains(request, "/log") {
			t.Errorf("unexpected request: %s", request)
		}
	}
}

func TestDomains(t *testing.T) {
	for _, test := range []struct{ name, code, want string }{
		{"Example.ORG.", "NOERROR", "example.org"},
		{"_dmarc.example.org.", "NXDOMAIN", "_dmarc.example.org"},
		{"db.shop.svc.cluster.local.", "NOERROR", "db.shop.svc.cluster.local"},
		{"db-0.db.shop.svc.cluster.local.", "NOERROR", "db.shop.svc.cluster.local"},
		{"10-42-0-5.db.shop.svc.cluster.local.", "NOERROR", "db.shop.svc.cluster.local"},
		{"example.org.shop.svc.cluster.local.", "NXDOMAIN", "cluster.local"},
		{"example.org.cluster.local.", "NXDOMAIN", "cluster.local"},
		{"10-42-0-5.shop.pod.cluster.local.", "NOERROR", "cluster.local"},
		{"shop.svc.cluster.local.", "NOERROR", "cluster.local"},
		{"cluster.local.", "NOERROR", "cluster.local"},
		{"notcluster.local.", "NXDOMAIN", "notcluster.local"},
		{"5.0.42.10.in-addr.arpa.", "NOERROR", "in-addr.arpa"},
		{"1.0.0.0.ip6.arpa.", "NXDOMAIN", "ip6.arpa"},
		{"10.42.0.5.", "NXDOMAIN", "other"},
		{".", "NOERROR", "other"},
		{"web-7d9f8b6c5d-x2k4q.", "NXDOMAIN", "other"},
		{"web-7d9f8b6c5d-x2k4q.", "SERVFAIL", "other"},
		{`evil",domain="x.example.org.`, "NOERROR", "other"},
		{`caf\195\169.example.org.`, "NOERROR", "other"},
		{`two\ words.example.org.`, "NOERROR", "other"},
		{`end\"\ NOERROR.example.org.`, "NOERROR", "other"},
	} {
		line := `[INFO] 10.42.0.5:50759 - 29008 "A IN ` + test.name + ` udp 41 false 4096" ` + test.code + ` qr,rd,ra 68 0.037s`
		client, name, code, ok := parseQuery(line)
		if !ok || client.String() != "10.42.0.5" || code != test.code {
			t.Errorf("%s: client %s, code %s, ok %v", test.name, client, code, ok)
		}
		if got := domain(name, code); got != test.want {
			t.Errorf("%s: got %s, want %s", test.name, got, test.want)
		}
	}
	for _, line := range []string{"", "[INFO] SIGTERM", `[INFO] x - 1 "A IN a. udp 41 false 512" NOERROR`,
		`[INFO] 10.42.0.5:1 "A IN a. udp 41 false 512" NOERROR`, `[INFO] 10.42.0.5:1 - 1 "A IN a." NOERROR`,
		`[INFO] 10.42.0.5:1 - 1 "A IN a. udp 41 false 512`} {
		if _, _, _, ok := parseQuery(line); ok {
			t.Errorf("accepted: %s", line)
		}
	}
}

func TestPageIsOpenMetrics(t *testing.T) {
	c, _ := testCollector(t, "node-a", testPods()...)
	cycle(t, c)
	cycle(t, c, fmt.Sprintf(internetLine, 900, 8000))
	response := httptest.NewRecorder()
	c.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if got := response.Header().Get("Content-Type"); !strings.HasPrefix(got, "application/openmetrics-text;") {
		t.Errorf("content type %s", got)
	}
	labels := `{workload="shop/web",direction="outgoing",target="203.0.113.9",port="443"}`
	// The second read ran 60 seconds after the start.
	start := "# TYPE watch_connections counter\n# HELP watch_connections New connections of a workload.\n" +
		"watch_connections_total" + labels + " 1\nwatch_connections_created" + labels + " 1767323105.500\n# TYPE "
	body := response.Body.String()
	if !strings.HasPrefix(body, start) || !strings.HasSuffix(body, "# TYPE watch_dns_queries counter\n# HELP watch_dns_queries DNS queries of a workload.\n# EOF\n") {
		t.Errorf("unexpected page:\n%s", body)
	}
	response = httptest.NewRecorder()
	c.ServeHTTP(response, httptest.NewRequest(http.MethodGet, "/", nil))
	if response.Code != http.StatusNotFound {
		t.Errorf("status %d for another path", response.Code)
	}
}

func TestFailures(t *testing.T) {
	table := filepath.Join(t.TempDir(), "table")
	fails := func(c *collector, message string) {
		t.Helper()
		if err := c.cycle(table, testStart); err == nil || !strings.Contains(err.Error(), message) {
			t.Errorf("got %v, want %s", err, message)
		}
	}
	c, cluster := testCollector(t, "node-a", testPods()...)
	cluster.failing = true
	fails(c, "read the first pod list: GET /api/v1/pods: 403")
	cluster.failing = false
	fails(c, "open the connection table")
	for _, line := range []string{
		"ipv4 2 tcp 6 1 ESTABLISHED\n",
		"ipv4 2 tcp 6 1 ESTABLISHED sport=1 src=10.42.0.5\n",
		strings.Replace(sameNodeLine, "src=10.42.0.5", "src=10.42.0.555", 1),
		strings.Replace(sameNodeLine, "sport=40001", "sport=70000", 1),
	} {
		if err := os.WriteFile(table, []byte(line), 0o600); err != nil {
			t.Fatal(err)
		}
		fails(c, "read the connection table: a line has an unknown format")
	}
	cluster.pods = []string{"{"}
	if err := c.readPods(); err == nil || !strings.Contains(err.Error(), "decode the pod list") {
		t.Errorf("got %v", err)
	}
	// A later failure of the API keeps the last list.
	cluster.pods = testPods()
	cycle(t, c)
	cluster.failing = true
	cycle(t, c, fmt.Sprintf(serviceLine, 1, 1))
	if got := page(t, c); !strings.Contains(got, `target="shop/db"`) {
		t.Errorf("the last pod list is not in use:\n%s", got)
	}
}

func TestStartNeedsAPod(t *testing.T) {
	t.Setenv("NODE_NAME", "")
	if err := collect("unused"); err == nil || !strings.Contains(err.Error(), "NODE_NAME") {
		t.Errorf("got %v", err)
	}
}

func TestEnableByteCounters(t *testing.T) {
	path := filepath.Join(t.TempDir(), "acct")
	if err := enableByteCounters(path); err == nil {
		t.Error("no error for a missing setting")
	}
	if _, err := os.Stat(path); err == nil {
		t.Error("the missing setting was created")
	}
	if err := os.WriteFile(path, []byte("0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := enableByteCounters(path); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != "1\n" {
		t.Errorf("got %q", got)
	}
}

// The limit of the container is 64 MB.
func TestMemoryOfALargeTable(t *testing.T) {
	path := filepath.Join(t.TempDir(), "table")
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	writer := bufio.NewWriter(file)
	for i := range 50_000 {
		line := strings.Replace(fmt.Sprintf(internetLine, i+1, i+1), "sport=40002", fmt.Sprintf("sport=%d", 10_000+i), 1)
		_, _ = writer.WriteString(strings.ReplaceAll(line, "203.0.113.9", fmt.Sprintf("198.51.100.%d", i%250+1)))
	}
	if err := writer.Flush(); err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	c, _ := testCollector(t, "node-a", testPods()...)
	heap := func() uint64 {
		var stats runtime.MemStats
		runtime.GC()
		runtime.ReadMemStats(&stats)
		return stats.HeapAlloc
	}
	before := heap()
	for range 2 {
		if err := c.cycle(path, testStart); err != nil {
			t.Fatal(err)
		}
	}
	used := int64(heap()) - int64(before)
	if len(c.conns) != 50_000 {
		t.Errorf("%d connections", len(c.conns))
	}
	t.Logf("live heap: %d KB", used>>10)
	if used > 24<<20 {
		t.Errorf("the live heap grew by %d MB", used>>20)
	}
}

func TestOnlyTheStandardLibrary(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil || len(files) == 0 {
		t.Fatalf("no files: %v", err)
	}
	for _, name := range files {
		file, err := parser.ParseFile(token.NewFileSet(), name, nil, parser.ImportsOnly)
		if err != nil {
			t.Fatal(err)
		}
		for _, imported := range file.Imports {
			if first, _, _ := strings.Cut(imported.Path.Value, "/"); strings.Contains(first, ".") {
				t.Errorf("%s imports %s", name, imported.Path.Value)
			}
		}
	}
}
