# Security rules for rendered manifests, checked with conftest (Step 5). Each rule adds a
# message to deny for every container that breaks it; conftest fails if deny isn't empty.
# A chart's schema guards only that chart's values; this checks what any chart renders.
package main

workload_kinds := {"Deployment", "StatefulSet", "DaemonSet", "Job"}

# The pod spec of a workload, or of a bare Pod (such as a chart's test hook).
pod_spec := input.spec.template.spec if workload_kinds[input.kind]
pod_spec := input.spec if input.kind == "Pod"

name := sprintf("%s/%s", [input.kind, input.metadata.name])

deny contains msg if {
  some c in pod_spec.containers
  not c.securityContext.runAsNonRoot
  not pod_spec.securityContext.runAsNonRoot
  msg := sprintf("%s: container %s may run as root (set runAsNonRoot: true)", [name, c.name])
}

deny contains msg if {
  some c in pod_spec.containers
  not c.securityContext.allowPrivilegeEscalation == false
  msg := sprintf("%s: container %s may escalate privileges (set allowPrivilegeEscalation: false)", [name, c.name])
}

deny contains msg if {
  some c in pod_spec.containers
  not "ALL" in object.get(c, ["securityContext", "capabilities", "drop"], [])
  msg := sprintf("%s: container %s keeps Linux capabilities (drop ALL)", [name, c.name])
}

deny contains msg if {
  some c in pod_spec.containers
  not c.resources.limits.memory
  msg := sprintf("%s: container %s has no memory limit", [name, c.name])
}

deny contains msg if {
  some c in pod_spec.containers
  not contains(c.image, ":")
  msg := sprintf("%s: container %s has an image without a tag (%s)", [name, c.name, c.image])
}

deny contains msg if {
  some c in pod_spec.containers
  endswith(c.image, ":latest")
  msg := sprintf("%s: container %s uses the tag latest (%s)", [name, c.name, c.image])
}

warn contains msg if {
  some c in pod_spec.containers
  not c.securityContext.readOnlyRootFilesystem
  msg := sprintf("%s: container %s can write to its root file system", [name, c.name])
}
