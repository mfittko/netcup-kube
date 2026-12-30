// Command cluster-watch counts which workload of the cluster talks to which target. It reads the connection table of
// the kernel and the query log of CoreDNS. It is independent of netcup-kube and uses only the standard library.
package main

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	interval       = 30 * time.Second
	listDelay      = 5 * time.Second // a new pod can send queries before its address is in the pod list
	listenAddress  = ":8080"
	groupLimit     = 200 // targets for each workload and direction, and domains for each workload
	serviceAccount = "/var/run/secrets/kubernetes.io/serviceaccount/"
)

func main() {
	log.SetFlags(0)
	if len(os.Args) == 3 {
		switch os.Args[1] {
		case "collector":
			log.Fatal(collect(os.Args[2]))
		case "byte-counters":
			if err := enableByteCounters(os.Args[2]); err != nil {
				log.Fatal(err)
			}
			stop := make(chan os.Signal, 1)
			signal.Notify(stop, syscall.SIGTERM, os.Interrupt)
			<-stop
			return
		}
	}
	log.Fatal("usage: cluster-watch collector <connection table> | cluster-watch byte-counters <setting file>")
}

// enableByteCounters never creates the file, because a missing setting means a wrong mount.
func enableByteCounters(path string) error {
	file, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return fmt.Errorf("open the setting of the byte counters: %w", err)
	}
	_, err = file.WriteString("1\n")
	if err = errors.Join(err, file.Close()); err != nil {
		return fmt.Errorf("switch the byte counters on: %w", err)
	}
	return nil
}

// collect returns only with an error.
func collect(table string) error {
	node, host := os.Getenv("NODE_NAME"), os.Getenv("KUBERNETES_SERVICE_HOST")
	if node == "" || host == "" {
		return errors.New("NODE_NAME and KUBERNETES_SERVICE_HOST must be set. Run the collector as a pod")
	}
	ca, err := os.ReadFile(serviceAccount + "ca.crt")
	if err != nil {
		return fmt.Errorf("read the CA of the Kubernetes API: %w", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(ca) {
		return errors.New("the CA file of the Kubernetes API holds no certificate")
	}
	c := newCollector(node, &api{
		url:       "https://" + net.JoinHostPort(host, os.Getenv("KUBERNETES_SERVICE_PORT")),
		tokenFile: serviceAccount + "token",
		client: &http.Client{
			Timeout:   10 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}},
		},
	}, time.Now())
	if err := c.cycle(table, time.Now()); err != nil {
		return err
	}
	// The port opens after the first read, so the readiness probe needs no page of its own.
	server := &http.Server{Addr: listenAddress, Handler: c, ReadTimeout: 10 * time.Second, WriteTimeout: 30 * time.Second}
	go func() { log.Fatal(server.ListenAndServe()) }()
	for now := range time.Tick(interval) {
		if err := c.cycle(table, now); err != nil {
			return err
		}
	}
	return nil
}

// ipKey is an address without the pointer of netip.Addr, which keeps the state of a connection small.
type ipKey = [16]byte

// connKey holds the original tuple and the server behind a Service, so another server is another connection.
type connKey struct {
	source, destination, server             ipKey
	sourcePort, destinationPort, serverPort uint16
	udp                                     bool
}

type conn struct {
	clientBytes, serverBytes uint64 // values of the last read
	client, server           side
	unanswered               bool
	beforeStart              bool
	reads                    uint8 // reads since the last one that showed the connection
}

// side is one end of a connection. Nothing of the connection counts for it until it has a flow.
type side struct {
	workload string // empty when no pod of this node has the address
	flow     *series
}

type pod struct {
	workload string
	started  string
	local    bool
	finished bool
}

// Indexes of series.values. A series of DNS queries uses only the first value.
const (
	connections = iota
	unanswered
	sentBytes
	receivedBytes
)

type series struct {
	labels  string
	created time.Time
	values  [4]uint64
}

// seriesSet keeps the order of creation for the output, and the members of each group for the limit.
type seriesSet struct {
	all    []*series
	groups map[string]map[string]*series
}

// get returns the series of a member. Members above the limit share the series of other.
func (s *seriesSet) get(group, member, other string, now time.Time) *series {
	members := s.groups[group]
	if members == nil {
		members = map[string]*series{}
		s.groups[group] = members
	}
	if found := members[member]; found != nil {
		return found
	}
	named := len(members)
	if members[other] != nil {
		named--
	}
	if named >= groupLimit {
		if members[other] != nil {
			return members[other]
		}
		member = other
	}
	created := &series{labels: group + "," + member, created: now}
	members[member] = created
	s.all = append(s.all, created)
	return created
}

// collector belongs to one goroutine. Only the page is shared with the HTTP server.
type collector struct {
	node    string
	api     *api
	now     time.Time
	started bool // false during the first read of the table

	pods     map[ipKey]pod
	podsRead time.Time // start of the last successful read of the pod list
	nodes    map[ipKey]bool
	dnsPods  []string // CoreDNS pods on this node
	dnsStart time.Time
	dnsRead  map[string]time.Time // time of the last line that was read, by pod

	conns   map[connKey]conn
	flows   seriesSet
	queries seriesSet
	page    atomic.Pointer[[]byte]
}

func newCollector(node string, client *api, now time.Time) *collector {
	return &collector{
		node: node, api: client, now: now, dnsStart: now,
		dnsRead: map[string]time.Time{},
		conns:   map[connKey]conn{},
		flows:   seriesSet{groups: map[string]map[string]*series{}},
		queries: seriesSet{groups: map[string]map[string]*series{}},
	}
}

func (c *collector) cycle(table string, now time.Time) error {
	c.now = now
	if err := c.readPods(); err != nil {
		if c.pods == nil {
			return fmt.Errorf("read the first pod list: %w", err)
		}
		log.Printf("the last pod list stays in use: %v", err)
	}
	file, err := os.Open(table)
	if err != nil {
		return fmt.Errorf("open the connection table: %w", err)
	}
	err = c.readTable(file)
	_ = file.Close()
	if err != nil {
		return fmt.Errorf("read the connection table: %w", err)
	}
	for _, name := range c.dnsPods {
		if err := c.readQueries(name); err != nil {
			log.Printf("the next read continues the query log of %s: %v", name, err)
		}
	}
	c.publish()
	return nil
}

// eachLine reads with bounded memory. It skips a line that is too long and a last line without an end.
func eachLine(r io.Reader, handle func([]byte) error) error {
	reader := bufio.NewReaderSize(r, 16<<10)
	skip := false
	for {
		line, err := reader.ReadSlice('\n')
		switch {
		case errors.Is(err, bufio.ErrBufferFull):
			skip = true
		case errors.Is(err, io.EOF):
			return nil
		case err != nil:
			return err
		case skip:
			skip = false
		default:
			if err := handle(line[:len(line)-1]); err != nil {
				return err
			}
		}
	}
}

func (c *collector) readTable(r io.Reader) error {
	if err := eachLine(r, c.readConnection); err != nil {
		return err
	}
	for key, known := range c.conns {
		known.reads++
		// The kernel can leave a line out when the table changes during a read, so one read without it is no end.
		if known.reads > 2 {
			c.end(key, known)
		} else {
			c.conns[key] = known
		}
	}
	c.started = true
	return nil
}

func (c *collector) readConnection(line []byte) error {
	key, read, ok, err := parseConnection(line)
	if err != nil || !ok {
		return err
	}
	last, known := c.conns[key]
	if known && last.reusedBy(read) {
		c.end(key, last)
		last, known = conn{}, false
	}
	if known {
		read.client, read.server, read.beforeStart = last.client, last.server, last.beforeStart
	} else if !c.started {
		read.beforeStart = true
		last = read // Only the bytes after this read count.
	}
	c.count(key, last, &read, !known)
	if read.client.workload == "" && read.server.workload == "" && !read.beforeStart {
		// Not stored, so that a pod that is missing in the list still counts with the next read.
		return nil
	}
	c.conns[key] = read
	return nil
}

// count adds what is new since the last read. A side without a flow gets one as soon as its pod is in the list. A new
// connection to an unknown address waits for one read, because the pod list can be older than the peer.
func (c *collector) count(key connKey, last conn, read *conn, isNew bool) {
	for _, end := range []struct {
		*side
		direction                              string
		own, peer                              ipKey
		sent, lastSent, received, lastReceived uint64
	}{
		{&read.client, "outgoing", key.source, key.server, read.clientBytes, last.clientBytes, read.serverBytes, last.serverBytes},
		{&read.server, "incoming", key.server, key.source, read.serverBytes, last.serverBytes, read.clientBytes, last.clientBytes},
	} {
		if end.flow == nil {
			if own := c.pods[end.own]; end.workload == "" && own.local {
				end.workload = own.workload
			}
			if end.workload == "" {
				continue
			}
			target := c.target(end.peer)
			if isNew && target == "internal" {
				continue
			}
			end.flow = c.flow(end.workload, end.direction, target, key.serverPort)
			if !read.beforeStart {
				end.flow.values[connections]++
				end.lastSent, end.lastReceived = 0, 0
			}
		}
		end.flow.values[sentBytes] += end.sent - end.lastSent
		end.flow.values[receivedBytes] += end.received - end.lastReceived
	}
}

// reusedBy tells whether a new connection took the tuple. A connection without byte counters never gets them later.
func (last conn) reusedBy(read conn) bool {
	return read.clientBytes < last.clientBytes || read.serverBytes < last.serverBytes ||
		read.unanswered && !last.unanswered ||
		last.clientBytes == 0 && read.clientBytes > 0
}

// end forgets a connection. A side that still waits counts now.
func (c *collector) end(key connKey, last conn) {
	c.count(key, last, &last, false)
	for _, flow := range []*series{last.client.flow, last.server.flow} {
		if flow != nil && last.unanswered {
			flow.values[unanswered]++
		}
	}
	delete(c.conns, key)
}

// parseConnection reads one line of /proc/net/nf_conntrack. The first tuple is the original direction, the second one
// the reply. ok is false for other protocols than TCP and UDP.
func parseConnection(line []byte) (key connKey, read conn, ok bool, err error) {
	var (
		addresses [2][2]netip.Addr // by tuple: source, destination
		ports     [2][2]uint16
		traffic   [2]uint64
	)
	position, tuple := 0, -1
	for field := range bytes.FieldsSeq(line) {
		position++
		if position == 3 {
			protocol := string(field)
			if protocol != "tcp" && protocol != "udp" {
				return key, read, false, nil
			}
			key.udp = protocol == "udp"
			continue
		}
		name, value, _ := bytes.Cut(field, []byte("="))
		if string(name) == "src" {
			tuple++
		}
		if tuple > 1 {
			break
		}
		var fieldErr error
		switch string(name) {
		case "[UNREPLIED]":
			read.unanswered = true
		case "src", "dst", "sport", "dport", "bytes":
			if tuple < 0 {
				return key, read, false, errUnknownLine
			}
			switch string(name) {
			case "src":
				addresses[tuple][0], fieldErr = netip.ParseAddr(string(value))
			case "dst":
				addresses[tuple][1], fieldErr = netip.ParseAddr(string(value))
			case "sport":
				ports[tuple][0], fieldErr = parsePort(value)
			case "dport":
				ports[tuple][1], fieldErr = parsePort(value)
			case "bytes":
				traffic[tuple], fieldErr = strconv.ParseUint(string(value), 10, 64)
			}
		}
		if fieldErr != nil {
			return key, read, false, errUnknownLine
		}
	}
	if !addresses[0][0].IsValid() || !addresses[0][1].IsValid() || !addresses[1][0].IsValid() {
		return key, read, false, errUnknownLine
	}
	key.source, key.sourcePort = addresses[0][0].As16(), ports[0][0]
	key.destination, key.destinationPort = addresses[0][1].As16(), ports[0][1]
	key.server, key.serverPort = addresses[1][0].As16(), ports[1][0]
	read.clientBytes, read.serverBytes = traffic[0], traffic[1]
	return key, read, true, nil
}

// The message omits the line, because it holds addresses.
var errUnknownLine = errors.New("a line has an unknown format")

func parsePort(value []byte) (uint16, error) {
	port, err := strconv.ParseUint(string(value), 10, 16)
	return uint16(port), err
}

func (c *collector) flow(workload, direction, target string, port uint16) *series {
	return c.flows.get(
		fmt.Sprintf(`workload="%s",direction="%s"`, workload, direction),
		fmt.Sprintf(`target="%s",port="%d"`, target, port),
		`target="other",port="other"`, c.now)
}

var sharedAddresses = netip.MustParsePrefix("100.64.0.0/10")

func (c *collector) target(key ipKey) string {
	if c.nodes[key] {
		return "node"
	}
	if found, ok := c.pods[key]; ok {
		return found.workload
	}
	address := netip.AddrFrom16(key).Unmap()
	if !address.IsGlobalUnicast() || address.IsPrivate() || sharedAddresses.Contains(address) {
		return "internal"
	}
	return address.String()
}

// podList holds the few fields that the collector needs.
type podList struct {
	Metadata struct {
		Continue string `json:"continue"`
	} `json:"metadata"`
	Items []podItem `json:"items"`
}

type podItem struct {
	Metadata struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
		Labels    struct {
			TemplateHash string `json:"pod-template-hash"`
			App          string `json:"k8s-app"`
		} `json:"labels"`
		OwnerReferences []struct {
			Kind       string `json:"kind"`
			Name       string `json:"name"`
			Controller bool   `json:"controller"`
		} `json:"ownerReferences"`
	} `json:"metadata"`
	Spec struct {
		NodeName    string `json:"nodeName"`
		HostNetwork bool   `json:"hostNetwork"`
	} `json:"spec"`
	Status struct {
		Phase     string `json:"phase"`
		StartTime string `json:"startTime"`
		HostIP    string `json:"hostIP"`
		HostIPs   []struct {
			IP string `json:"ip"`
		} `json:"hostIPs"`
		PodIPs []struct {
			IP string `json:"ip"`
		} `json:"podIPs"`
	} `json:"status"`
}

var numericEnding = regexp.MustCompile(`-[0-9]+$`)

func (p *podItem) workload() string {
	name := p.Metadata.Name
	for i, owner := range p.Metadata.OwnerReferences {
		// The controller wins over other owners.
		if i > 0 && !owner.Controller {
			continue
		}
		switch owner.Kind {
		case "StatefulSet", "DaemonSet":
			name = owner.Name
		case "ReplicaSet":
			name = strings.TrimSuffix(owner.Name, "-"+p.Metadata.Labels.TemplateHash)
		case "Job":
			name = numericEnding.ReplaceAllString(owner.Name, "")
		default:
			name = owner.Kind
		}
	}
	// The creator of a pod chooses the text of the owner, and Kubernetes accepts each character in it.
	if !plainName.MatchString(name) {
		name = "other"
	}
	return p.Metadata.Namespace + "/" + name
}

// replaces tells which pod owns an address. A finished pod keeps the address in its status, also after its reuse.
func (p pod) replaces(other pod) bool {
	if p.finished != other.finished {
		return other.finished
	}
	return p.started > other.started
}

// readPods replaces the lists only after it read all pages.
func (c *collector) readPods() error {
	pods, nodes := map[ipKey]pod{}, map[ipKey]bool{}
	var dnsPods []string
	next := ""
	for {
		// The decoder holds one page in memory, and one pod can be large.
		body, err := c.api.get("/api/v1/pods", url.Values{"limit": {"10"}, "continue": {next}})
		if err != nil {
			return err
		}
		var page podList
		err = json.NewDecoder(body).Decode(&page)
		// The client uses the connection again only after a read to the end.
		_, _ = io.Copy(io.Discard, body)
		_ = body.Close()
		if err != nil {
			return fmt.Errorf("decode the pod list: %w", err)
		}
		for _, item := range page.Items {
			hostIPs := []string{item.Status.HostIP}
			for _, host := range item.Status.HostIPs {
				hostIPs = append(hostIPs, host.IP)
			}
			for _, host := range hostIPs {
				if address, err := netip.ParseAddr(host); err == nil {
					nodes[address.As16()] = true
				}
			}
			if item.Spec.HostNetwork {
				continue
			}
			found := pod{
				workload: item.workload(),
				started:  item.Status.StartTime,
				local:    item.Spec.NodeName == c.node,
				finished: item.Status.Phase == "Succeeded" || item.Status.Phase == "Failed",
			}
			for _, ip := range item.Status.PodIPs {
				address, err := netip.ParseAddr(ip.IP)
				if err != nil {
					continue
				}
				if other, ok := pods[address.As16()]; !ok || found.replaces(other) {
					pods[address.As16()] = found
				}
			}
			if found.local && item.Status.Phase == "Running" &&
				item.Metadata.Namespace == "kube-system" && item.Metadata.Labels.App == "kube-dns" {
				dnsPods = append(dnsPods, item.Metadata.Name)
			}
		}
		next = page.Metadata.Continue
		if next == "" {
			break
		}
	}
	c.pods, c.podsRead, c.nodes, c.dnsPods = pods, c.now, nodes, dnsPods
	return nil
}

func (c *collector) readQueries(podName string) error {
	since, ok := c.dnsRead[podName]
	if !ok {
		since = c.dnsStart
	}
	body, err := c.api.get("/api/v1/namespaces/kube-system/pods/"+url.PathEscape(podName)+"/log",
		url.Values{"timestamps": {"true"}, "sinceTime": {since.UTC().Format(time.RFC3339Nano)}})
	if err != nil {
		return err
	}
	defer func() { _ = body.Close() }()
	return eachLine(body, func(line []byte) error {
		stamp, text, _ := strings.Cut(string(line), " ")
		at, err := time.Parse(time.RFC3339Nano, stamp)
		// The API rounds sinceTime down to a second, so it repeats lines.
		if err != nil || !at.After(since) {
			return nil
		}
		if at.After(c.podsRead.Add(-listDelay)) {
			return nil // The next read takes this line with a newer pod list.
		}
		c.dnsRead[podName] = at
		client, name, code, ok := parseQuery(text)
		if !ok {
			return nil
		}
		if found, ok := c.pods[client.As16()]; ok {
			c.queries.get(fmt.Sprintf(`workload="%s"`, found.workload), fmt.Sprintf(`domain="%s"`, domain(name, code)),
				`domain="other"`, c.now).values[connections]++
		}
		return nil
	})
}

// parseQuery reads one line in the default format of the CoreDNS plugin "log":
//
//	[INFO] 10.42.0.5:50759 - 29008 "A IN example.org. udp 41 false 4096" NOERROR qr,rd,ra 68 0.037s
//
// The client chooses the name. CoreDNS puts a backslash before each space and quote in it, so the first quote with a
// space behind it ends the query.
func parseQuery(line string) (client netip.Addr, name, code string, ok bool) {
	head, rest, _ := strings.Cut(line, ` "`)
	query, result, ok := strings.Cut(rest, `" `)
	fields := strings.Split(query, " ")
	remote, isInfo := strings.CutPrefix(head, "[INFO] ")
	remote, _, hasID := strings.Cut(remote, " - ")
	address, err := netip.ParseAddrPort(remote)
	if !ok || !isInfo || !hasID || err != nil || len(fields) < 7 {
		return client, "", "", false
	}
	code, _, _ = strings.Cut(result, " ")
	return address.Addr(), strings.Join(fields[2:len(fields)-4], " "), code, true
}

var plainName = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)

// domain shortens a name, so that no address of a pod and no random part of a pod name becomes a label.
func domain(name, code string) string {
	if !plainName.MatchString(name) {
		return "other"
	}
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	// A name without a dot can be the name of a pod.
	if _, err := netip.ParseAddr(name); err == nil || !strings.Contains(name, ".") {
		return "other"
	}
	for _, zone := range []string{"in-addr.arpa", "ip6.arpa", "cluster.local"} {
		if name != zone && !strings.HasSuffix(name, "."+zone) {
			continue
		}
		service, isService := strings.CutSuffix(name, ".svc.cluster.local")
		labels := strings.Split(service, ".")
		// The search list of a pod creates names that do not exist.
		if !isService || len(labels) < 2 || code == "NXDOMAIN" {
			return zone
		}
		return strings.Join(labels[len(labels)-2:], ".") + ".svc.cluster.local"
	}
	return name
}

type api struct {
	url       string
	tokenFile string
	client    *http.Client
}

func (a *api) get(path string, query url.Values) (io.ReadCloser, error) {
	// Kubernetes renews the token in the file.
	token, err := os.ReadFile(a.tokenFile)
	if err != nil {
		return nil, fmt.Errorf("read the Kubernetes token: %w", err)
	}
	request, err := http.NewRequest(http.MethodGet, a.url+path+"?"+query.Encode(), nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	response, err := a.client.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		_ = response.Body.Close()
		return nil, fmt.Errorf("GET %s: %s", path, response.Status)
	}
	return response.Body, nil
}

// publish renders the page once for each read, so that a slow reader never stops the collector.
func (c *collector) publish() {
	var page bytes.Buffer
	if last := c.page.Load(); last != nil {
		page.Grow(len(*last) + len(*last)/8)
	}
	for _, family := range []struct {
		name, help string
		set        *seriesSet
		value      int
	}{
		{"watch_connections", "New connections of a workload.", &c.flows, connections},
		{"watch_unanswered_connections", "Connections that ended without an answer.", &c.flows, unanswered},
		{"watch_sent_bytes", "Bytes that the workload sent.", &c.flows, sentBytes},
		{"watch_received_bytes", "Bytes that the workload received.", &c.flows, receivedBytes},
		{"watch_dns_queries", "DNS queries of a workload.", &c.queries, connections},
	} {
		fmt.Fprintf(&page, "# TYPE %s counter\n# HELP %s %s\n", family.name, family.name, family.help)
		for _, s := range family.set.all {
			created := s.created.UnixMilli()
			fmt.Fprintf(&page, "%s_total{%s} %d\n%s_created{%s} %d.%03d\n",
				family.name, s.labels, s.values[family.value], family.name, s.labels, created/1000, created%1000)
		}
	}
	page.WriteString("# EOF\n")
	content := page.Bytes()
	c.page.Store(&content)
}

func (c *collector) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/metrics" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "application/openmetrics-text; version=1.0.0; charset=utf-8")
	_, _ = w.Write(*c.page.Load())
}
