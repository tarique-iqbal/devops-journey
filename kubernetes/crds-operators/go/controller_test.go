package main

import (
	"context"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/tools/events"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

// TestReconcile runs the reconciler against controller-runtime's fake client (an in-memory
// API server): finalizer, owned objects, status, and deletion. Run: go test ./...
func TestReconcile(t *testing.T) {
	ctx := context.Background()
	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = addToScheme(scheme)
	two := int32(2)
	website := &Website{
		TypeMeta:   metav1.TypeMeta{APIVersion: GroupVersion.String(), Kind: "Website"},
		ObjectMeta: metav1.ObjectMeta{Name: "lab-blog", Namespace: "lab-operators", Generation: 1},
		Spec:       WebsiteSpec{Title: "Blog <b>", Message: "hi", Color: "purple", Replicas: &two},
	}
	c := fake.NewClientBuilder().WithScheme(scheme).WithStatusSubresource(&Website{}).WithObjects(website).Build()
	recorder := events.NewFakeRecorder(10)
	r := &WebsiteReconciler{Client: c, Recorder: recorder, Namespace: "lab-operators", Image: "nginx:1.27-alpine"}
	key := types.NamespacedName{Namespace: "lab-operators", Name: "lab-blog"}
	reconcile := func(step string) {
		if _, err := r.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
			t.Fatalf("%s: %v", step, err)
		}
	}

	reconcile("first sight")
	var got Website
	_ = c.Get(ctx, key, &got)
	if len(got.Finalizers) != 1 || got.Finalizers[0] != finalizer {
		t.Fatalf("finalizer not added: %v", got.Finalizers)
	}

	reconcile("objects")
	var deployment appsv1.Deployment
	if err := c.Get(ctx, key, &deployment); err != nil {
		t.Fatalf("no Deployment: %v", err)
	}
	if *deployment.Spec.Replicas != 2 || deployment.OwnerReferences[0].Kind != "Website" {
		t.Fatalf("Deployment wrong: replicas %d, owners %v", *deployment.Spec.Replicas, deployment.OwnerReferences)
	}
	var page corev1.ConfigMap
	_ = c.Get(ctx, types.NamespacedName{Namespace: "lab-operators", Name: "lab-blog-page"}, &page)
	if !strings.Contains(page.Data["index.html"], "Blog &lt;b&gt;") {
		t.Fatalf("title not escaped: %s", page.Data["index.html"])
	}
	var service corev1.Service
	if err := c.Get(ctx, key, &service); err != nil {
		t.Fatalf("no Service: %v", err)
	}
	_ = c.Get(ctx, key, &got)
	if got.Status.URL == "" || len(got.Status.Conditions) != 1 || got.Status.Conditions[0].Reason != "Progressing" {
		t.Fatalf("status wrong: %+v", got.Status)
	}

	// The pods become ready.
	deployment.Status.Replicas, deployment.Status.ReadyReplicas = 2, 2
	if err := c.Status().Update(ctx, &deployment); err != nil {
		t.Fatalf("update Deployment status: %v", err)
	}
	reconcile("ready")
	_ = c.Get(ctx, key, &got)
	if got.Status.ReadyReplicas != 2 || got.Status.Conditions[0].Status != metav1.ConditionTrue {
		t.Fatalf("not ready: %+v", got.Status)
	}
	rv := got.ResourceVersion
	reconcile("nothing changed")
	_ = c.Get(ctx, key, &got)
	if got.ResourceVersion != rv {
		t.Fatalf("status written although nothing changed")
	}

	// Delete: the finalizer holds the Website until Reconcile removes it.
	if err := c.Delete(ctx, &got); err != nil {
		t.Fatalf("delete: %v", err)
	}
	reconcile("deleting")
	if err := c.Get(ctx, key, &got); err == nil {
		t.Fatalf("Website still there: finalizers %v", got.Finalizers)
	}
	reconcile("gone")
	close(recorder.Events)
	for e := range recorder.Events {
		t.Log("event:", e)
	}
}
