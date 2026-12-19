package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"html"
	"reflect"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/intstr"
	appsv1ac "k8s.io/client-go/applyconfigurations/apps/v1"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
	metav1ac "k8s.io/client-go/applyconfigurations/meta/v1"
	"k8s.io/client-go/tools/events"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"
)

const finalizer = "lab.example.com/goodbye"

var colors = map[string]string{"teal": "#0f766e", "orange": "#c2410c", "purple": "#7e22ce"}

// WebsiteReconciler makes a Website's ConfigMap, Deployment and Service match its spec.
type WebsiteReconciler struct {
	client.Client
	Recorder  events.EventRecorder
	Namespace string
	Image     string
}

// Reconcile is called with the name of a Website whenever it, or an object it owns, changes,
// and again after an error (with back-off). Like the Python version it compares states and
// doesn't care which event woke it, so it's safe to call any number of times. Returning an
// error retries; returning nil waits for the next change.
func (r *WebsiteReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var website Website
	if err := r.Get(ctx, req.NamespacedName, &website); err != nil {
		// Not found: deleted, and the garbage collector removes what it owned.
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}

	// Being deleted: do the cleanup the finalizer stands for (outside the cluster, in a real
	// operator), then remove it so the API server can delete the Website.
	if !website.DeletionTimestamp.IsZero() {
		if controllerutil.ContainsFinalizer(&website, finalizer) {
			logger.Info("being deleted; cleaning up, then removing the finalizer", "finalizer", finalizer)
			controllerutil.RemoveFinalizer(&website, finalizer)
			return ctrl.Result{}, r.Update(ctx, &website)
		}
		return ctrl.Result{}, nil
	}

	// First sight: add the finalizer. The update is a change, so Reconcile runs again.
	if controllerutil.AddFinalizer(&website, finalizer) {
		if err := r.Update(ctx, &website); err != nil {
			return ctrl.Result{}, err
		}
		r.Recorder.Eventf(&website, nil, corev1.EventTypeNormal, "Adopted", "Reconcile", "%s manages this website", manager)
		logger.Info("new; finalizer added")
		return ctrl.Result{}, nil
	}

	// Make the owned objects match the spec, with server-side apply: create or update, and
	// take back any field someone else changed (ForceOwnership).
	for _, obj := range r.desiredObjects(&website) {
		if err := r.Apply(ctx, obj, client.FieldOwner(manager), client.ForceOwnership); err != nil {
			return ctrl.Result{}, fmt.Errorf("apply: %w", err)
		}
	}

	// Report what is running. The Deployment comes from the cache, which the apply above may
	// not have reached yet; a later event corrects the status.
	var deployment appsv1.Deployment
	if err := r.Get(ctx, req.NamespacedName, &deployment); client.IgnoreNotFound(err) != nil {
		return ctrl.Result{}, err
	}
	want := replicas(&website)
	ready := deployment.Status.ReadyReplicas
	status := website.Status.DeepCopy()
	status.Replicas = deployment.Status.Replicas
	status.ReadyReplicas = ready
	status.Selector = "lab.example.com/website=" + website.Name
	status.URL = fmt.Sprintf("http://%s.%s.svc.cluster.local", website.Name, website.Namespace)
	status.ObservedGeneration = website.Generation
	condition := metav1.Condition{
		Type: "Ready", Status: metav1.ConditionFalse, Reason: "Progressing",
		Message:            fmt.Sprintf("%d of %d pods ready", ready, want),
		ObservedGeneration: website.Generation,
	}
	if ready == want {
		condition.Status, condition.Reason = metav1.ConditionTrue, "AllReplicasReady"
	}
	// SetStatusCondition keeps lastTransitionTime unless the status changes.
	changed := meta.SetStatusCondition(&status.Conditions, condition)

	// Write the status only when it changed: each write is a change to the Website, which
	// would queue it again.
	if !reflect.DeepEqual(*status, website.Status) {
		base := website.DeepCopy()
		website.Status = *status
		if err := r.Status().Patch(ctx, &website, client.MergeFrom(base)); err != nil {
			return ctrl.Result{}, err
		}
		logger.Info("status updated", "generation", website.Generation, "ready", ready, "want", want)
		if changed {
			r.Recorder.Eventf(&website, nil, corev1.EventTypeNormal, condition.Reason, "Reconcile", "%s", condition.Message)
		}
	}
	return ctrl.Result{}, nil
}

func replicas(website *Website) int32 {
	if website.Spec.Replicas == nil {
		return 1
	}
	return *website.Spec.Replicas
}

func page(spec WebsiteSpec) string {
	title, message := html.EscapeString(spec.Title), html.EscapeString(spec.Message)
	color, ok := colors[spec.Color]
	if !ok {
		color = colors["teal"]
	}
	return fmt.Sprintf("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>%s</title></head>\n"+
		"<body style=\"background:%s;color:white;font-family:sans-serif;padding:2em\">\n"+
		"<h1>%s</h1>\n<p>%s</p>\n<p><small>Made by %s (Go)</small></p>\n</body></html>\n",
		title, color, title, message, manager)
}

// desiredObjects returns the ConfigMap, Deployment and Service a Website should have, as
// apply configurations: only the fields this operator owns. Each has the Website as its
// controller owner, so the garbage collector deletes it with the Website, and Owns() in
// main.go maps its changes back to the Website.
func (r *WebsiteReconciler) desiredObjects(website *Website) []runtime.ApplyConfiguration {
	name, ns := website.Name, website.Namespace
	owner := metav1ac.OwnerReference().
		WithAPIVersion(GroupVersion.String()).WithKind("Website").
		WithName(name).WithUID(website.UID).
		WithController(true).WithBlockOwnerDeletion(true)
	labels := map[string]string{
		"app.kubernetes.io/name": "website", "app.kubernetes.io/instance": name,
		"app.kubernetes.io/managed-by": manager, "lab.example.com/website": name,
	}
	selector := map[string]string{"lab.example.com/website": name}

	content := page(website.Spec)
	sum := sha256.Sum256([]byte(content))
	checksum := hex.EncodeToString(sum[:])[:12]

	configMap := corev1ac.ConfigMap(name+"-page", ns).
		WithLabels(labels).WithOwnerReferences(owner).
		WithData(map[string]string{"index.html": content})

	deployment := appsv1ac.Deployment(name, ns).
		WithLabels(labels).WithOwnerReferences(owner).
		WithSpec(appsv1ac.DeploymentSpec().
			WithReplicas(replicas(website)).
			WithSelector(metav1ac.LabelSelector().WithMatchLabels(selector)).
			WithTemplate(corev1ac.PodTemplateSpec().
				// The checksum changes with the page, so a new page rolls the pods.
				WithLabels(labels).
				WithAnnotations(map[string]string{"lab.example.com/page-checksum": checksum}).
				WithSpec(corev1ac.PodSpec().
					WithContainers(corev1ac.Container().
						WithName("nginx").WithImage(r.Image).
						WithPorts(corev1ac.ContainerPort().WithName("http").WithContainerPort(80)).
						WithReadinessProbe(corev1ac.Probe().WithHTTPGet(
							corev1ac.HTTPGetAction().WithPath("/").WithPort(intstr.FromString("http")))).
						WithResources(corev1ac.ResourceRequirements().
							WithRequests(corev1.ResourceList{
								corev1.ResourceCPU:    resource.MustParse("10m"),
								corev1.ResourceMemory: resource.MustParse("16Mi"),
							}).
							WithLimits(corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("64Mi")})).
						WithVolumeMounts(corev1ac.VolumeMount().WithName("page").WithMountPath("/usr/share/nginx/html"))).
					WithVolumes(corev1ac.Volume().WithName("page").
						WithConfigMap(corev1ac.ConfigMapVolumeSource().WithName(name + "-page"))))))

	service := corev1ac.Service(name, ns).
		WithLabels(labels).WithOwnerReferences(owner).
		WithSpec(corev1ac.ServiceSpec().
			WithSelector(selector).
			WithPorts(corev1ac.ServicePort().WithName("http").WithPort(80).
				WithTargetPort(intstr.FromString("http"))))

	return []runtime.ApplyConfiguration{configMap, deployment, service}
}
