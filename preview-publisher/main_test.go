package main

import (
	"context"
	"encoding/json"
	"io"

	"net"
	"net/http"
	"net/http/httptest"

	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestRelayHTTP(t *testing.T) {
	const host = "oc-0123456789abcdef01234567.example.ts.net"
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host || r.URL.Path != "/app" || r.Header.Get("Tailscale-User-Login") != "" || r.Header.Get("X-Forwarded-Proto") != "https" {
			t.Error("unexpected request forwarded")
		}
		io.WriteString(w, "ok")
	}))
	defer target.Close()
	ip, port, _ := net.SplitHostPort(target.Listener.Addr().String())
	n, _ := strconv.Atoi(port)
	future, past := time.Now().Add(time.Minute), time.Now().Add(-time.Minute)
	for _, tc := range []struct {
		host           string
		until, expires time.Time
		status         int
	}{
		{host, future, future, 200},
		{host + ":443", future, future, 200},
		{"unknown.example.ts.net", future, future, 404},
		{host, past, future, 404},
		{host, future, past, 404},
	} {
		h := &relay{routes: map[string]route{host: {publication{IP: ip, Port: n, Expires: tc.expires}, tc.until}}}
		r := httptest.NewRequest("GET", "http://"+tc.host+"/app", nil)
		r.Header.Set("Tailscale-User-Login", "private")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		if w.Code != tc.status || w.Code == 200 && w.Body.String() != "ok" {
			t.Error(w.Code)
		}
	}
}

type fixture struct {
	t        *testing.T
	k        *cluster
	mu       sync.Mutex
	objects  map[string]ingress
	revision string
	created  atomic.Int32
}

func setup(t *testing.T) *fixture {
	f := &fixture{t: t, objects: map[string]ingress{}, revision: "1"}
	server := httptest.NewServer(f)
	t.Cleanup(server.Close)
	f.k = &cluster{base: server.URL, domain: "example.ts.net", client: server.Client(), token: func() ([]byte, error) { return []byte("test"), nil }}
	return f
}

func (f *fixture) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	type obj = map[string]any
	if r.Header.Get("Authorization") != "Bearer test" {
		f.t.Error("wrong cluster auth")
	}
	enc := json.NewEncoder(w)
	switch {
	case r.Method == "GET" && r.URL.Path == services+"demo":
		enc.Encode(obj{"metadata": obj{"name": "demo", "uid": "uid", "resourceVersion": f.revision, "creationTimestamp": time.Now().UTC().Add(-time.Hour)},
			"spec": obj{"type": "ClusterIP", "selector": obj{"run": "demo"}, "clusterIP": "10.43.1.2", "ports": []obj{{"protocol": "TCP", "port": 80}}}})
	case r.Method == "POST" && r.URL.Path == ingresses:
		var raw struct {
			Metadata metadata
			Spec     struct {
				IngressClassName string
				TLS              []struct{ Hosts []string }
				DefaultBackend   struct {
					Service struct {
						Name string
						Port struct{ Number int }
					}
				}
			}
		}
		if json.NewDecoder(r.Body).Decode(&raw) != nil {
			f.t.Error("bad ingress")
			return
		}
		m, s := raw.Metadata, raw.Spec
		if m.Annotations["tailscale.com/funnel"] != "true" || m.Annotations["tailscale.com/tags"] != "tag:opencode-funnel" ||
			s.IngressClassName != "tailscale" || s.DefaultBackend.Service.Name != "preview-relay" || s.DefaultBackend.Service.Port.Number != 80 ||
			len(s.TLS) != 1 || len(s.TLS[0].Hosts) != 1 || s.TLS[0].Hosts[0] != m.Name {
			f.t.Error("unexpected ingress")
		}
		m.UID = "object"
		i := ingress{Metadata: m}
		i.Status.LoadBalancer.Ingress = []struct{ Hostname string }{{m.Name + ".example.ts.net"}}
		f.objects[m.Name] = i
		f.created.Add(1)
		w.WriteHeader(201)
	case r.Method == "GET" && r.URL.Path == ingresses:
		var items []ingress
		for _, i := range f.objects {
			items = append(items, i)
		}
		enc.Encode(obj{"items": items})
	case r.Method == "DELETE" && strings.HasPrefix(r.URL.Path, ingresses+"/"):
		var d struct{ Preconditions struct{ UID string } }
		if json.NewDecoder(r.Body).Decode(&d) != nil || d.Preconditions.UID != "object" {
			f.t.Error("missing UID precondition")
		}
		delete(f.objects, strings.TrimPrefix(r.URL.Path, ingresses+"/"))
	default:
		f.t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		w.WriteHeader(404)
	}
}

func (f *fixture) prepare() publication {
	p, err := f.k.prepare(f.t.Context(), "demo", 80, 1)
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}
func TestTargetChangedDuringApproval(t *testing.T) {
	f := setup(t)
	p := f.prepare()
	f.mu.Lock()
	f.revision = "2"
	f.mu.Unlock()
	if f.k.create(t.Context(), p) == nil || f.created.Load() != 0 {
		t.Fatal("changed target published")
	}
}
func TestRelayLifecycle(t *testing.T) {
	for _, mode := range []string{"revoke", "expiry", "revision", "lost API"} {
		t.Run(mode, func(t *testing.T) {
			f := setup(t)
			o := f.prepare()
			c := f.k
			if err := c.create(t.Context(), o); err != nil {
				t.Fatal(err)
			}
			r := &relay{}
			r.refresh(t.Context(), c)
			if r.routes[o.Host].Name != o.Name {
				t.Fatal("missing route")
			}
			switch mode {
			case "revoke":
				if err := c.revoke(t.Context(), o.Name); err != nil {
					t.Fatal(err)
				}
			case "revision":
				f.mu.Lock()
				f.revision = "3"
				f.mu.Unlock()
			case "expiry":
				f.mu.Lock()
				o.Expires = time.Now().Add(-time.Minute)
				data, _ := json.Marshal(o)
				f.objects[o.Name].Metadata.Annotations[recordKey] = string(data)
				f.mu.Unlock()
			case "lost API":
				ctx, cancel := context.WithCancel(t.Context())
				cancel()
				r.refresh(ctx, c)
				if len(r.routes) != 0 {
					t.Fatal("stale routes")
				}
				return
			}
			r.refresh(t.Context(), c)
			if len(r.routes) != 0 {
				t.Fatal("did not stop serving")
			}
			c.reap(t.Context())
			if items, err := c.list(t.Context()); err != nil || len(items) > 0 {
				t.Fatal("stale ingress")
			}
		})
	}
}
