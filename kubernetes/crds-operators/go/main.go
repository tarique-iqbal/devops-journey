// lab-website-operator, the Go version: the same operator as ../website_operator.py, built on
// controller-runtime, the library behind kubebuilder and the Operator SDK and most operators.
// What the Python version writes by hand, controller-runtime provides:
//   - informers: one list and watch per type, shared by every controller, with a local cache
//     that Get and List read from (no API call per read);
//   - a rate-limited work queue with retries and back-off;
//   - leader election through a Lease, so several replicas can run and only one acts;
//   - health endpoints, metrics, graceful shutdown.
//
// What's left to write is the reconciler in controller.go.
package main

import (
	"os"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
)

const manager = "lab-website-operator" // field manager, managed-by label, Lease name

func main() {
	ctrl.SetLogger(zap.New())
	log := ctrl.Log.WithName("setup")

	namespace := os.Getenv("POD_NAMESPACE") // from the Downward API: watch only this namespace
	image := os.Getenv("WEB_IMAGE")
	if namespace == "" || image == "" {
		log.Info("POD_NAMESPACE and WEB_IMAGE must be set")
		os.Exit(1)
	}

	scheme := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(scheme); err != nil { // the built-in types
		panic(err)
	}
	if err := addToScheme(scheme); err != nil { // Website
		panic(err)
	}

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme: scheme,
		// Cache (and so watch) only this namespace, which a namespaced Role allows.
		Cache:                         cache.Options{DefaultNamespaces: map[string]cache.Config{namespace: {}}},
		LeaderElection:                true,
		LeaderElectionID:              manager,
		LeaderElectionNamespace:       namespace,
		LeaderElectionReleaseOnCancel: true, // hand over at once on shutdown
		HealthProbeBindAddress:        ":8081",
		Metrics:                       metricsserver.Options{BindAddress: ":8080"},
	})
	if err != nil {
		log.Error(err, "can't create the manager")
		os.Exit(1)
	}

	reconciler := &WebsiteReconciler{
		Client:    mgr.GetClient(),
		Recorder:  mgr.GetEventRecorder(manager), // events.k8s.io/v1 Events
		Namespace: namespace,
		Image:     image,
	}
	// For: reconcile on every change to a Website. Owns: also on every change to a Deployment,
	// Service or ConfigMap whose controller ownerReference is a Website (that Website is
	// queued), which is how drift is noticed.
	err = ctrl.NewControllerManagedBy(mgr).
		For(&Website{}).
		Owns(&appsv1.Deployment{}).
		Owns(&corev1.Service{}).
		Owns(&corev1.ConfigMap{}).
		Complete(reconciler)
	if err != nil {
		log.Error(err, "can't create the controller")
		os.Exit(1)
	}

	_ = mgr.AddHealthzCheck("healthz", healthz.Ping)
	_ = mgr.AddReadyzCheck("readyz", healthz.Ping)

	log.Info("starting", "namespace", namespace)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		log.Error(err, "manager stopped")
		os.Exit(1)
	}
}
