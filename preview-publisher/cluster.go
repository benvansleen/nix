package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
)

const (
	identity  = "/var/run/secrets/kubernetes.io/serviceaccount/"
	services  = "/api/v1/namespaces/opencode-dev/services/"
	ingresses = "/apis/networking.k8s.io/v1/namespaces/opencode-public/ingresses"
	recordKey = "opencode.vansleen.dev/publication"
)

var (
	serviceName = regexp.MustCompile(`^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$`)
	publicName  = regexp.MustCompile(`^oc-[a-f0-9]{24}$`)
	missing     = errors.New("not found")
)

type cluster struct {
	base, domain string
	client       *http.Client
	token        func() ([]byte, error)
}

func inCluster() (*cluster, error) {
	pool := x509.NewCertPool()
	ca, err := os.ReadFile(identity + "ca.crt")
	if err != nil || !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("missing Kubernetes CA")
	}
	host := net.JoinHostPort(os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT"))
	domain := strings.TrimSuffix(os.Getenv("TAILNET_DOMAIN"), ".")
	if !regexp.MustCompile(`^[a-z0-9-]+\.ts\.net$`).MatchString(domain) {
		return nil, errors.New("invalid tailnet domain")
	}
	return &cluster{
		base: "https://" + host, domain: domain,
		token: func() ([]byte, error) { return os.ReadFile(identity + "token") },
		client: &http.Client{
			Transport:     &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
			Timeout:       4 * time.Second,
		},
	}, nil
}

func (c *cluster) call(ctx context.Context, method, path string, input, output any) error {
	var body bytes.Buffer
	if input != nil {
		if err := json.NewEncoder(&body).Encode(input); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, &body)
	if err != nil {
		return err
	}
	token, err := c.token()
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	req.Header.Set("Content-Type", "application/json")
	res, err := c.client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode == 404 {
		return missing
	}
	if res.StatusCode/100 != 2 {
		return fmt.Errorf("Kubernetes status %d", res.StatusCode)
	}
	if output != nil {
		return json.NewDecoder(io.LimitReader(res.Body, 2<<20)).Decode(output)
	}
	return nil
}

type metadata struct {
	Name, UID, ResourceVersion string
	CreationTimestamp          time.Time
	DeletionTimestamp          *time.Time
	Annotations                map[string]string
}

type service struct {
	Metadata metadata
	Spec     struct {
		Type, ClusterIP string
		Selector        map[string]string
		Ports           []struct {
			Port     int
			Protocol string
		}
	}
}

// A grant covers a live Service. Bind its UID and resourceVersion so even
// changing the selector and then restoring it requires a fresh approval.
type publication struct {
	Name, Host, Service, UID, Revision, IP string
	Port                                   int
	Expires                                time.Time
}

func (c *cluster) resolve(ctx context.Context, name string, port int) (publication, error) {
	if !serviceName.MatchString(name) || port < 1 || port > 65535 {
		return publication{}, missing
	}
	var s service
	if err := c.call(ctx, "GET", services+name, nil, &s); err != nil {
		return publication{}, err
	}
	m, spec := s.Metadata, s.Spec
	if m.Name != name || m.UID == "" || m.ResourceVersion == "" || m.DeletionTimestamp != nil || spec.Type != "ClusterIP" ||
		len(spec.Selector) == 0 || net.ParseIP(spec.ClusterIP).To4() == nil || !strings.HasPrefix(spec.ClusterIP, "10.43.") {
		return publication{}, missing
	}
	for _, p := range spec.Ports {
		if p.Port == port && p.Protocol == "TCP" {
			return publication{Service: name, Port: port, UID: m.UID, Revision: m.ResourceVersion, IP: spec.ClusterIP, Expires: m.CreationTimestamp.Add(24 * time.Hour)}, nil
		}
	}
	return publication{}, missing
}

func (c *cluster) valid(ctx context.Context, p publication) error {
	if !publicName.MatchString(p.Name) || p.Host != p.Name+"."+c.domain || !time.Now().Before(p.Expires) {
		return missing
	}
	now, err := c.resolve(ctx, p.Service, p.Port)
	if err != nil {
		return err
	}
	if p.Expires.After(now.Expires) || now.UID != p.UID || now.IP != p.IP || now.Revision != p.Revision {
		return missing
	}
	return nil
}

type ingress struct {
	Metadata metadata
	Status   struct {
		LoadBalancer struct{ Ingress []struct{ Hostname string } }
	}
}

func (i ingress) publication() (publication, bool) {
	var p publication
	err := json.Unmarshal([]byte(i.Metadata.Annotations[recordKey]), &p)
	return p, err == nil && publicName.MatchString(p.Name) && p.Name == i.Metadata.Name && i.Metadata.UID != ""
}

func (i ingress) ready(p publication) bool {
	entries := i.Status.LoadBalancer.Ingress
	return i.Metadata.DeletionTimestamp == nil && len(entries) == 1 && strings.TrimSuffix(entries[0].Hostname, ".") == p.Host
}

func (c *cluster) list(ctx context.Context) ([]ingress, error) {
	var list struct{ Items []ingress }
	err := c.call(ctx, "GET", ingresses, nil, &list)
	return list.Items, err
}

func (c *cluster) create(ctx context.Context, p publication) error {
	if err := c.valid(ctx, p); err != nil {
		return err
	}
	record, err := json.Marshal(p)
	if err != nil {
		return err
	}
	type obj = map[string]any
	return c.call(ctx, "POST", ingresses, obj{
		"apiVersion": "networking.k8s.io/v1", "kind": "Ingress",
		"metadata": obj{"name": p.Name, "annotations": obj{
			"tailscale.com/funnel": "true", "tailscale.com/tags": "tag:opencode-funnel", recordKey: string(record),
		}},
		"spec": obj{"ingressClassName": "tailscale", "tls": []obj{{"hosts": []string{p.Name}}},
			"defaultBackend": obj{"service": obj{"name": "preview-relay", "port": obj{"number": 80}}},
		},
	}, nil)
}

func (c *cluster) remove(ctx context.Context, i ingress) error {
	p, ok := i.publication()
	if !ok {
		return missing
	}
	return c.call(ctx, "DELETE", ingresses+"/"+p.Name, map[string]any{
		"preconditions": map[string]string{"uid": i.Metadata.UID},
	}, nil)
}
