package main

import (
	"cmp"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/mfittko/netcup-kube/internal/target"
	"github.com/spf13/cobra"
)

const (
	eventAge          = time.Hour
	addressTimeout    = 10 * time.Second
	certificateMargin = 14 * 24 * time.Hour
)

// addressTransport sends the address checks. Only the test binary replaces it. An http.Client is not
// used, because it follows redirects and its errors can quote a response header.
var addressTransport http.RoundTripper = http.DefaultTransport

type checkData struct {
	Recipe    string          `json:"recipe"`
	Namespace string          `json:"namespace"`
	Workloads []workloadState `json:"workloads"`
	Pods      []podCheck      `json:"pods"`
	Events    []eventCheck    `json:"events"`
	Addresses []addressCheck  `json:"addresses"`
}

type podCheck struct {
	Name     string         `json:"name"`
	Ready    bool           `json:"ready"`
	Reason   string         `json:"reason"`
	Restarts int            `json:"restarts"`
	LastExit *containerExit `json:"lastExit"`
}

// containerExit is also the part of a container status that kubectl returns, without its message.
type containerExit struct {
	Container  string     `json:"container"`
	Reason     string     `json:"reason"`
	ExitCode   int        `json:"exitCode"`
	FinishedAt *time.Time `json:"finishedAt"`
}

func (e *containerExit) String() string {
	text := fmt.Sprintf("last exit %s with code %d", cmp.Or(e.Reason, "unknown"), e.ExitCode)
	if e.FinishedAt != nil {
		text += " at " + e.FinishedAt.Format(time.RFC3339)
	}
	return text
}

type eventCheck struct {
	Object   string    `json:"object"`
	Reason   string    `json:"reason"`
	Count    int       `json:"count"`
	LastSeen time.Time `json:"lastSeen"`
}

type addressCheck struct {
	Ingress  string     `json:"ingress"`
	URL      string     `json:"url"`
	Status   *int       `json:"status"`
	NotAfter *time.Time `json:"certificateNotAfter"`
}

// event has no field for the message, because a message can hold the output of an app.
type event struct {
	Metadata                 objectMeta
	InvolvedObject           struct{ Kind, Name string }
	Type, Reason             string
	Count                    int
	LastTimestamp, EventTime time.Time
	Series                   struct {
		Count            int
		LastObservedTime time.Time
	}
}

func (e event) lastSeen() time.Time {
	return slices.MaxFunc([]time.Time{e.Series.LastObservedTime, e.LastTimestamp, e.EventTime, e.Metadata.CreationTimestamp}, time.Time.Compare)
}

type ingress struct {
	Metadata objectMeta
	Spec     struct{ Rules []struct{ Host string } }
}

// deploymentOf returns the name of the Deployment that created a ReplicaSet.
func deploymentOf(replicaSet string) string {
	return replicaSet[:max(strings.LastIndex(replicaSet, "-"), 0)]
}

func appCheck(cmd *cobra.Command, args []string) error {
	return report(cmd, func(r *result) (string, error) {
		conf, err := loadAppConf(args[0])
		if err != nil {
			return "", refusal{error: err, code: "recipe-invalid", object: "recipe"}
		}
		data := checkData{conf.recipe, "", []workloadState{}, []podCheck{}, []eventCheck{}, []addressCheck{}}
		err = conf.run(func(a appRun) error {
			r.Target, data.Namespace = a.target, a.namespace
			deployments, err := a.deployments(conf.Workloads)
			if err != nil {
				return err
			}
			pods, err := list[pod](a, "pods")
			if err != nil {
				return err
			}
			events, err := list[event](a, "events")
			if err != nil {
				return err
			}
			var ingresses []ingress
			if len(conf.Checks) > 0 {
				if ingresses, err = list[ingress](a, "ingresses"); err != nil {
					return err
				}
			}
			for i, d := range deployments {
				data.Workloads = append(data.Workloads, r.workload(a.namespace, conf.Workloads[i], d))
			}
			data.addPods(r, conf.Workloads, pods)
			data.addEvents(r, conf.Workloads, events)
			return data.addAddresses(a.ctx, r, conf.Checks, ingresses)
		})
		r.Data = data
		if err != nil {
			return "", err
		}
		return data.text(r), nil
	})
}

func (data *checkData) addPods(r *result, workloads []string, pods []pod) {
	for _, p := range pods {
		if !slices.ContainsFunc(p.Metadata.OwnerReferences, func(o owner) bool {
			return o.Kind == "ReplicaSet" && slices.Contains(workloads, deploymentOf(o.Name))
		}) {
			continue
		}
		name := p.Metadata.Name
		state := podCheck{Name: name, Ready: p.Status.Conditions.ready(), Reason: p.reason()}
		if p.notReady() {
			r.stuckPod(p)
		}
		for _, c := range slices.Concat(p.Status.InitContainerStatuses, p.Status.ContainerStatuses) {
			if c.RestartCount == 0 {
				continue
			}
			state.Restarts += c.RestartCount
			message := fmt.Sprintf("the container %s restarted, count %d", c.Name, c.RestartCount)
			if exit := c.LastState.Terminated; exit != nil {
				exit.Container = c.Name
				message += ", " + exit.String()
				if last := state.LastExit; last == nil || exit.FinishedAt != nil && (last.FinishedAt == nil || exit.FinishedAt.After(*last.FinishedAt)) {
					state.LastExit = exit
				}
			}
			r.addNext("warning", "container-restarted", "pod", data.Namespace, name, message,
				"logs "+target.ShellQuote(name)+" -c "+target.ShellQuote(c.Name)+" --previous --tail=50")
		}
		data.Pods = append(data.Pods, state)
	}
}

// addEvents adds one entry for each object and reason. It uses the pods that addPods selected: the
// name of a pod alone does not tell a pod of the Deployment "a" from the pod "a-db-0" of a StatefulSet.
func (data *checkData) addEvents(r *result, workloads []string, events []event) {
	for _, e := range events {
		kind, name, seen := e.InvolvedObject.Kind, e.InvolvedObject.Name, e.lastSeen()
		declared := kind == "Deployment" && slices.Contains(workloads, name) ||
			kind == "ReplicaSet" && slices.Contains(workloads, deploymentOf(name)) ||
			kind == "Pod" && slices.ContainsFunc(data.Pods, func(p podCheck) bool { return p.Name == name })
		if !declared || e.Type != "Warning" || now().Sub(seen) >= eventAge {
			continue
		}
		object, count := strings.ToLower(kind)+"/"+name, max(e.Count, e.Series.Count, 1)
		i := slices.IndexFunc(data.Events, func(c eventCheck) bool { return c.Object == object && c.Reason == e.Reason })
		if i < 0 {
			data.Events = append(data.Events, eventCheck{object, e.Reason, count, seen})
			continue
		}
		data.Events[i].Count += count
		if seen.After(data.Events[i].LastSeen) {
			data.Events[i].LastSeen = seen
		}
	}
	for _, e := range data.Events {
		kind, name, _ := strings.Cut(e.Object, "/")
		r.addNext("warning", "warning-event", kind, data.Namespace, name,
			fmt.Sprintf("warning event %s, count %d, last seen %s", e.Reason, e.Count, e.LastSeen.Format(time.RFC3339)),
			"events --for "+target.ShellQuote(e.Object))
	}
}

// addAddresses sends one request to each host of each Ingress in checks. A host without a fixed name has no address to check.
func (data *checkData) addAddresses(ctx context.Context, r *result, checks map[string]string, ingresses []ingress) error {
	for _, name := range slices.Sorted(maps.Keys(checks)) {
		seen := map[string]bool{"": true}
		for _, in := range ingresses {
			if in.Metadata.Name != name {
				continue
			}
			for _, rule := range in.Spec.Rules {
				if seen[rule.Host] || strings.HasPrefix(rule.Host, "*") {
					continue
				}
				seen[rule.Host] = true
				address := addressCheck{Ingress: name, URL: (&url.URL{Scheme: "https", Host: rule.Host, Path: checks[name]}).String()}
				add := func(severity, code, message string) {
					r.addNext(severity, code, "ingress", data.Namespace, name, address.URL+" "+message, "get ingress "+target.ShellQuote(name))
				}
				if err := address.request(ctx, add); err != nil {
					return err
				}
				data.Addresses = append(data.Addresses, address)
			}
		}
	}
	return nil
}

// request returns only the error of an interrupt. No finding repeats an error of the transport, because it can quote the response.
func (c *addressCheck) request(parent context.Context, add func(severity, code, message string)) error {
	ctx, cancel := context.WithTimeout(parent, addressTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.URL, nil)
	var response *http.Response
	if err == nil {
		response, err = addressTransport.RoundTrip(req)
	}
	if parent.Err() != nil {
		return fmt.Errorf("the addresses could not be checked: %w", parent.Err())
	}
	if invalid := (*tls.CertificateVerificationError)(nil); errors.As(err, &invalid) && len(invalid.UnverifiedCertificates) > 0 {
		c.NotAfter = &invalid.UnverifiedCertificates[0].NotAfter
		add("error", "certificate-invalid", "has a certificate that is not valid for this host; it ends at "+c.NotAfter.Format(time.RFC3339))
		return nil
	}
	if err != nil {
		add("error", "address-failed", "gave no valid answer")
		return nil
	}
	_ = response.Body.Close()
	c.Status, c.NotAfter = &response.StatusCode, &response.TLS.PeerCertificates[0].NotAfter
	if *c.Status >= 500 {
		add("error", "address-failed", fmt.Sprintf("answered with the status %d", *c.Status))
	}
	if c.NotAfter.Sub(now()) <= certificateMargin {
		add("warning", "certificate-expires", "has a certificate that ends at "+c.NotAfter.Format(time.RFC3339))
	}
	return nil
}

func (data *checkData) text(r *result) string {
	var b textReport
	b.line("target: context %s, server %s", r.Target.Context, r.Target.Server)
	b.line("recipe: %s in %s", data.Recipe, data.Namespace)
	b.section("workloads", len(data.Workloads))
	for _, w := range data.Workloads {
		b.line("  %s: %d ready, %d wanted", w.Name, w.Ready, w.Wanted)
	}
	b.section("pods", len(data.Pods))
	for _, p := range data.Pods {
		text := "ready"
		if !p.Ready {
			text = "not ready, " + p.Reason
		}
		text += fmt.Sprintf(", restarts %d", p.Restarts)
		if p.LastExit != nil {
			text += ", container " + p.LastExit.Container + " " + p.LastExit.String()
		}
		b.line("  %s: %s", p.Name, text)
	}
	b.section("warning events of the last hour", len(data.Events))
	for _, e := range data.Events {
		b.line("  %s: %s, count %d, last seen %s", e.Object, e.Reason, e.Count, e.LastSeen.Format(time.RFC3339))
	}
	b.section("addresses", len(data.Addresses))
	for _, a := range data.Addresses {
		text := "no valid answer"
		if a.Status != nil {
			text = fmt.Sprintf("status %d", *a.Status)
		}
		if a.NotAfter != nil {
			text += ", certificate ends at " + a.NotAfter.Format(time.RFC3339)
		}
		b.line("  %s: %s", a.URL, text)
	}
	b.findings(r)
	return b.String()
}
