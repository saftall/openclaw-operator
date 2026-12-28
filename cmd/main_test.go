/*
Copyright 2026 Paperclip Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0
*/

package main

import (
	"context"
	"net"
	"reflect"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	collectorpb "go.opentelemetry.io/proto/otlp/collector/metrics/v1"
	metricspb "go.opentelemetry.io/proto/otlp/metrics/v1"
	"google.golang.org/grpc"
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/metrics"
)

func TestParseWatchNamespaces(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want []string
	}{
		{name: "empty", in: "", want: nil},
		{name: "whitespace only", in: "   ", want: nil},
		{name: "single", in: "team-a", want: []string{"team-a"}},
		{name: "multiple", in: "team-a,team-b,team-c", want: []string{"team-a", "team-b", "team-c"}},
		{name: "trims spaces", in: " team-a , team-b ", want: []string{"team-a", "team-b"}},
		{name: "drops empty entries", in: "team-a,,team-b,", want: []string{"team-a", "team-b"}},
		{name: "deduplicates", in: "team-a,team-b,team-a", want: []string{"team-a", "team-b"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := parseWatchNamespaces(tc.in)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("parseWatchNamespaces(%q) = %#v, want %#v", tc.in, got, tc.want)
			}
		})
	}
}

// Regression tests for #586: adding the operator namespace to DefaultNamespaces
// started informers there for every watched type, which the chart's namespaced
// Roles do not grant, so the manager failed to start.
func TestBuildCacheOptions_DefaultNamespacesExcludeOperatorNamespace(t *testing.T) {
	opts := buildCacheOptions([]string{"team-a", "team-b"}, "openclaw-operator-system")

	if _, ok := opts.DefaultNamespaces["openclaw-operator-system"]; ok {
		t.Error("operator namespace must not be in DefaultNamespaces - it would start an informer per watched type there")
	}
	for _, ns := range []string{"team-a", "team-b"} {
		if _, ok := opts.DefaultNamespaces[ns]; !ok {
			t.Errorf("watched namespace %q missing from DefaultNamespaces", ns)
		}
	}
	if len(opts.DefaultNamespaces) != 2 {
		t.Errorf("DefaultNamespaces = %d entries, want 2", len(opts.DefaultNamespaces))
	}
}

func TestBuildCacheOptions_SecretsReachOperatorNamespace(t *testing.T) {
	opts := buildCacheOptions([]string{"team-a"}, "openclaw-operator-system")

	var secretCfg *cache.ByObject
	for obj, cfg := range opts.ByObject {
		if _, ok := obj.(*corev1.Secret); ok {
			c := cfg
			secretCfg = &c
		}
	}
	if secretCfg == nil {
		t.Fatal("expected a per-object cache config for Secrets")
	}

	// The backup credentials Secret lives in the operator namespace, and the
	// watched namespaces still need their own Secret reads.
	for _, ns := range []string{"team-a", "openclaw-operator-system"} {
		if _, ok := secretCfg.Namespaces[ns]; !ok {
			t.Errorf("Secret informer should cover namespace %q", ns)
		}
	}
}

// When the operator watches its own namespace, it must not appear twice.
func TestBuildCacheOptions_OperatorNamespaceAlsoWatched(t *testing.T) {
	opts := buildCacheOptions([]string{"openclaw-operator-system", "team-a"}, "openclaw-operator-system")

	if len(opts.DefaultNamespaces) != 2 {
		t.Errorf("DefaultNamespaces = %d entries, want 2", len(opts.DefaultNamespaces))
	}
	if _, ok := opts.DefaultNamespaces["openclaw-operator-system"]; !ok {
		t.Error("an explicitly watched operator namespace should still be in DefaultNamespaces")
	}
}

func TestResolveNativeSidecars_ExplicitModes(t *testing.T) {
	// Explicit modes must not touch the cluster, so nil config and reader
	// are fine.
	for mode, want := range map[string]bool{"true": true, "false": false} {
		got, err := resolveNativeSidecars(mode, nil, nil)
		if err != nil {
			t.Fatalf("resolveNativeSidecars(%q) error: %v", mode, err)
		}
		if got != want {
			t.Errorf("resolveNativeSidecars(%q) = %v, want %v", mode, got, want)
		}
	}
	if _, err := resolveNativeSidecars("yes", nil, nil); err == nil {
		t.Error("expected an error for an invalid mode")
	}
}

// otlpCollector is an OTLP gRPC receiver that keeps what it gets.
type otlpCollector struct {
	collectorpb.UnimplementedMetricsServiceServer

	mu       sync.Mutex
	received []*metricspb.ResourceMetrics
}

func (c *otlpCollector) Export(_ context.Context, req *collectorpb.ExportMetricsServiceRequest) (*collectorpb.ExportMetricsServiceResponse, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.received = append(c.received, req.GetResourceMetrics()...)
	return &collectorpb.ExportMetricsServiceResponse{}, nil
}

// The exporter, the Prometheus bridge and the SDK are separate modules that are
// updated separately. This checks that together they still deliver the metrics
// of the controller-runtime registry to a collector.
func TestSetupOTLPMetrics_DeliversRegistryToCollector(t *testing.T) {
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	collector := &otlpCollector{}
	server := grpc.NewServer()
	collectorpb.RegisterMetricsServiceServer(server, collector)
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(server.Stop)

	counter := prometheus.NewCounter(prometheus.CounterOpts{Name: "otlp_delivery_test_total", Help: "Test counter."})
	histogram := prometheus.NewHistogram(prometheus.HistogramOpts{Name: "otlp_delivery_test_seconds", Help: "Test histogram.", Buckets: []float64{1, 5}})
	metrics.Registry.MustRegister(counter, histogram)
	t.Cleanup(func() {
		metrics.Registry.Unregister(counter)
		metrics.Registry.Unregister(histogram)
	})
	counter.Add(3)
	for _, v := range []float64{0.5, 2, 10} {
		histogram.Observe(v)
	}

	shutdown, err := setupOTLPMetrics(listener.Addr().String(), true)
	if err != nil {
		t.Fatalf("setupOTLPMetrics: %v", err)
	}
	// Shutdown exports once more, so the test does not wait for the interval.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := shutdown(ctx); err != nil {
		t.Fatalf("shutdown: %v", err)
	}

	collector.mu.Lock()
	defer collector.mu.Unlock()
	if len(collector.received) == 0 {
		t.Fatal("the collector received nothing")
	}
	resource := map[string]string{}
	received := map[string]*metricspb.Metric{}
	for _, rm := range collector.received {
		for _, attr := range rm.GetResource().GetAttributes() {
			resource[attr.GetKey()] = attr.GetValue().GetStringValue()
		}
		for _, sm := range rm.GetScopeMetrics() {
			for _, m := range sm.GetMetrics() {
				received[m.GetName()] = m
			}
		}
	}

	if got := resource["service.name"]; got != "openclaw-operator" {
		t.Errorf("service.name = %q, want openclaw-operator", got)
	}
	if got := resource["service.version"]; got != version {
		t.Errorf("service.version = %q, want %q", got, version)
	}

	sum := received["otlp_delivery_test_total"].GetSum()
	if len(sum.GetDataPoints()) != 1 {
		t.Fatalf("counter data points = %d, want 1", len(sum.GetDataPoints()))
	}
	if got := sum.GetDataPoints()[0].GetAsDouble(); got != 3 || !sum.GetIsMonotonic() {
		t.Errorf("counter = %v (monotonic %v), want 3 (monotonic true)", got, sum.GetIsMonotonic())
	}

	points := received["otlp_delivery_test_seconds"].GetHistogram().GetDataPoints()
	if len(points) != 1 {
		t.Fatalf("histogram data points = %d, want 1", len(points))
	}
	if p := points[0]; p.GetCount() != 3 || p.GetSum() != 12.5 ||
		!slices.Equal(p.GetExplicitBounds(), []float64{1, 5}) || !slices.Equal(p.GetBucketCounts(), []uint64{1, 1, 1}) {
		t.Errorf("histogram = count %d, sum %v, bounds %v, buckets %v; want 3, 12.5, [1 5], [1 1 1]",
			p.GetCount(), p.GetSum(), p.GetExplicitBounds(), p.GetBucketCounts())
	}
}
