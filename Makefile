# Every workflow in this repo is a target here. Targets that are not built
# yet stop with an error, so a missing step is never skipped silently.
#
# Written for GNU Make 3.81, the version macOS ships.

include versions.env

# Personal settings such as AWS_PROFILE. See local.mk.example.
-include local.mk

SHELL := /bin/bash
.DEFAULT_GOAL := help

AWS_REGION ?= eu-central-1
export AWS_REGION

# Make 3.81 exports an unset variable as an empty string, which the AWS CLI
# reads as a profile named "". Export the profile only when it is set.
ifdef AWS_PROFILE
export AWS_PROFILE
endif

# Repository and revision Argo CD deploys from. The defaults are this
# clone's origin and current branch, so a fork works without changes. An SSH
# remote is turned into HTTPS, which needs no key for a public repository.
GIT_REPO_URL ?= $(shell git remote get-url origin | sed -E 's|^git@([^:]+):|https://\1/|')
GIT_REVISION ?= $(shell git rev-parse --abbrev-ref HEAD)

# Domain of the dev environments on EKS, for example dev.example.com: an
# environment named alice answers on alice.dev.example.com. Optional. Like
# the repository and revision, make platform writes it in the cluster, not
# in Git, so a fork deploys with its own domain without changing any file.
# Without it, the components in platform/dns/ aren't deployed.
DOMAIN ?=

# true deploys a preview of every pull request with the label preview, on
# EKS, from a repository on GitHub (platform/dev-envs/previews.yaml). Like
# the domain, make platform writes it in the cluster. Without it, the
# components in platform/previews/ aren't deployed, and there are no
# previews.
PREVIEWS ?= false

# Each cluster gets its own kubeconfig inside the repo (gitignored), so a
# command meant for kind can't reach EKS, and ~/.kube/config is never changed.
# Override on the command line: make argocd-ui CLUSTER=kind
CLUSTER ?= eks
KUBECONFIG := $(CURDIR)/.kube/$(CLUSTER)
export KUBECONFIG

CLUSTER_NAME ?= on-demand-dev-envs

# Override to use another OpenTofu binary: make plan TOFU=/path/to/tofu
TOFU ?= tofu
EKS_TOFU := $(TOFU) -chdir=infra/eks

# Pass APPLY_ARGS=-auto-approve to skip OpenTofu's confirmation prompt.
APPLY_ARGS ?=

# infra/eks reads its settings from these variables, so versions stay
# defined in versions.env only.
export TF_VAR_region := $(AWS_REGION)
export TF_VAR_cluster_name := $(CLUSTER_NAME)
export TF_VAR_kubernetes_version := $(KUBERNETES_VERSION)
export TF_VAR_eks_ami_release_version := $(EKS_AMI_RELEASE_VERSION)
export TF_VAR_pod_identity_agent_addon_version := $(POD_IDENTITY_AGENT_ADDON_VERSION)
export TF_VAR_coredns_addon_version := $(COREDNS_ADDON_VERSION)
export TF_VAR_ebs_csi_addon_version := $(EBS_CSI_ADDON_VERSION)

# EKS_AMI_RELEASE_VERSION looks like 1.36.5-20261112. Karpenter names the
# same AMI release al2023@v20261112.
KARPENTER_AMI_ALIAS := al2023@v$(word 2,$(subst -, ,$(EKS_AMI_RELEASE_VERSION)))

# On a cluster with a domain, Argo CD's UI answers on
# <ARGOCD_PREFIX><domain>, for example argocd.dev.example.com.
ARGOCD_PREFIX := $(shell sed -n 's/^domainPrefix: *//p' platform/argocd/app.yaml)

# Argo CD reads values from Git, not from make. The few values in platform/
# that must match settings here are written out there, and make lint checks
# them. A key may appear several times (also as a list item); every
# occurrence must match. Usage: $(call check_value,<file>,<key>,<expected>)
check_value = v=$$(sed -n 's|^[ -]*$(2): *||p' $(1) | sort -u); \
  [ "$$v" = "$(3)" ] || { echo "$(1): $(2) is '$$v', expected '$(3)'" >&2; exit 1; }

not_implemented = @echo "make $@: not implemented yet" >&2; exit 1

# What make lint checks.
PLATFORM_APPS := $(wildcard platform/*/app.yaml platform/eks/*/app.yaml platform/dns/*/app.yaml platform/previews/*/app.yaml)
KUSTOMIZATIONS := $(wildcard platform/*/kustomization.yaml platform/eks/*/kustomization.yaml platform/dns/*/kustomization.yaml platform/previews/*/kustomization.yaml)
# The pull request workflow sets it to the kustomize release Argo CD
# bundles (versions.env). Locally, the one built into kubectl is enough.
KUSTOMIZE ?= kubectl kustomize

# The checks on an environment's manifests as Argo CD renders them, an awk
# program that reads them on its input. env names the environment in its
# messages. With a replicas field, self-heal would undo the count KEDA sets.
# CNPG rejects 0 instances: Postgres scales to zero by hibernation instead,
# and with the hibernation annotation in the chart, self-heal would undo the
# value the policy in platform/postgres-hibernation sets. A sync wave other
# than the InterceptorRoute's would make a sync wait for a hibernated
# Postgres, or for an app that can't start. Through the interceptor, the
# app's route and the InterceptorRoutes must name the same hosts: the
# interceptor answers a host it has no InterceptorRoute for with a 404, and
# an InterceptorRoute for a host the route doesn't name is never reached.
# The two charts derive an entry point's host each on their own.
RENDERED_CHECKS = '/^---/ { kind = ""; list = "" } /^kind: / { kind = $$2 } \
  list != "" && !/^ +- / { list = "" } \
  list == "route" { h = $$2; gsub(/"/, "", h); routed[h] = 1 } \
  list == "interceptor" { h = $$2; gsub(/"/, "", h); intercepted[h] = 1; through = 1 } \
  kind == "HTTPRoute" && /^  hostnames:/ { list = "route" } \
  kind == "InterceptorRoute" && /^    - hosts:/ { list = "interceptor" } \
  kind == "Deployment" && /^  replicas:/ { print env ": a Deployment sets replicas" > "/dev/stderr"; bad = 1 } \
  kind == "Cluster" && /^  instances: *0 *$$/ { print env ": the CNPG Cluster has 0 instances" > "/dev/stderr"; bad = 1 } \
  /argocd\.argoproj\.io\/sync-wave:/ && !(kind == "InterceptorRoute" && /"-1"/) { print env ": a " kind " sets a sync wave" > "/dev/stderr"; bad = 1 } \
  kind == "Cluster" && /cnpg\.io\/hibernation/ { print env ": the CNPG Cluster sets cnpg.io/hibernation" > "/dev/stderr"; bad = 1 } \
  END { if (through) { \
      for (h in routed) if (!(h in intercepted)) { print env ": the route answers on " h ", which no InterceptorRoute names" > "/dev/stderr"; bad = 1 } \
      for (h in intercepted) if (!(h in routed)) { print env ": an InterceptorRoute names " h ", which the route does not answer on" > "/dev/stderr"; bad = 1 } } \
    exit bad }'

.PHONY: help state plan up kubeconfig platform argocd-ui env idle watch call-api demo-reset destroy local-up hooks lint eks-init

help: ## List targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# Run once per AWS account and region. make destroy never deletes this
# bucket, because destroy needs the state stored in it.
state: ## Create the S3 bucket for OpenTofu state (once per account and region)
	infra/eks/state-bucket.sh create

# -reconfigure, because the backend settings change with CLUSTER_NAME, and
# each cluster's state lives under its own key.
eks-init:
	@bucket=$$(infra/eks/state-bucket.sh name) && \
	$(EKS_TOFU) init -input=false -reconfigure \
	  -backend-config="bucket=$$bucket" \
	  -backend-config="region=$(AWS_REGION)" \
	  -backend-config="key=eks/$(CLUSTER_NAME).tfstate"

plan: eks-init ## Show what make up would change in AWS, without changing anything
	$(EKS_TOFU) plan

up: eks-init ## Create or update the EKS cluster: VPC, Cilium, system nodes, Karpenter's AWS resources
	$(EKS_TOFU) apply $(APPLY_ARGS)
	@$(MAKE) --no-print-directory kubeconfig

kubeconfig: ## Write the EKS cluster's kubeconfig to .kube/eks
	aws eks update-kubeconfig --name $(CLUSTER_NAME) --alias $(CLUSTER_NAME) \
	  --kubeconfig $(KUBECONFIG) $(if $(AWS_PROFILE),--profile $(AWS_PROFILE))
	@echo "To use it in your shell: export KUBECONFIG=$(KUBECONFIG)"

# Nothing can deploy Argo CD before it runs, so bootstrap.sh installs it
# once, with the ApplicationSet in platform/root. From then on Argo CD
# manages everything, itself included, from GIT_REPO_URL at GIT_REVISION:
# changes must be pushed first. Run it again to deploy another revision, for
# example main after a merge.
platform: ## Install Argo CD, which then manages itself and the platform from Git
	GIT_REPO_URL=$(GIT_REPO_URL) GIT_REVISION=$(GIT_REVISION) \
	  EKS=$(if $(filter eks,$(CLUSTER)),true,false) DOMAIN=$(DOMAIN) PREVIEWS=$(PREVIEWS) \
	  platform/argocd/bootstrap.sh
	@echo "Argo CD deploys from $(GIT_REPO_URL) at $(GIT_REVISION). See it with: make argocd-ui"

# Plain HTTP: argocd-server doesn't serve HTTPS (server.insecure in
# platform/argocd/values.yaml). The connection stays on your machine.
argocd-ui: ## Open the Argo CD UI on http://localhost:8080 and print the admin password
	@domain=$$(kubectl -n argocd get secret in-cluster -o jsonpath='{.metadata.annotations.domain}' 2>/dev/null); \
	  if [ -n "$$domain" ]; then echo "Also on https://$(ARGOCD_PREFIX)$$domain, with GitHub login or this admin account."; fi
	@echo "User: admin  Password: $$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
	kubectl -n argocd port-forward service/argocd-server 8080:80

# A dev environment is a folder in envs/, which Argo CD deploys once it is
# pushed (platform/dev-envs). This only writes the folder; no cluster
# changes. APP picks the chart in apps/<APP>/chart.
APP ?= qna-board
env: ## Add a dev environment to envs/: make env NAME=<env> [APP=<app>], then commit and push it
	platform/dev-envs/new-env.sh "$(NAME)" "$(APP)"

# Read only.
idle: ## Show how long a dev environment has run and when it last got a request: make idle NAME=<env>
	platform/dev-envs/idle.sh "$(NAME)"

# Read only.
watch: ## Show a dev environment's starts and stops as they happen, with timings: make watch NAME=<env>
	demo/watch.sh "$(NAME)"

# Sends requests, so it can start the environment and a Karpenter node.
call-api: ## Call a dev environment's API as a client outside the cluster would, until it answers: make call-api NAME=<env>
	@DOMAIN='$(DOMAIN)' demo/call-api.sh "$(NAME)"

# Changes GitHub, not the cluster: it removes the previews label from open
# pull requests, and opens a pull request that you merge.
demo-reset: ## Put the demo back in its starting state, between rehearsals: deletes previews, opens a pull request to merge
	@GIT_REPO_URL='$(GIT_REPO_URL)' GIT_REVISION='$(GIT_REVISION)' demo/reset.sh

# Kubernetes created load balancers, volumes and Karpenter instances that
# aren't in the OpenTofu state. teardown.sh deletes them first; otherwise
# they keep billing and block the VPC deletion.
destroy: eks-init ## Delete dev environments and Karpenter nodes, then the cluster
	infra/eks/teardown.sh $(CLUSTER_NAME)
	$(EKS_TOFU) destroy $(APPLY_ARGS)

local-up: ## Create a kind cluster with Cilium and the platform, no AWS
	$(not_implemented)

# Git doesn't run the hooks a repository brings by itself. This tells Git,
# for this clone only, to run the ones in .githooks/. To undo it:
# git config --unset core.hooksPath
hooks: ## Check every commit for AWS account IDs and your domain before it's made
	git config core.hooksPath .githooks

lint: ## Check formatting, validate the code, charts and scripts, and check the rules in AGENTS.md
	$(TOFU) fmt -check -recursive infra
	$(EKS_TOFU) init -backend=false -input=false >/dev/null
	$(EKS_TOFU) validate
	helm lint --quiet infra/eks/charts/* $(dir $(wildcard platform/*/Chart.yaml platform/eks/*/Chart.yaml platform/dns/*/Chart.yaml platform/previews/*/Chart.yaml))
	@# The ApplicationSet in platform/dev-envs sets these two values.
	helm lint --quiet $(dir $(wildcard apps/*/chart/Chart.yaml)) --set environment=lint,host=lint.localhost
	@# host from the ApplicationSet, the rest as in an apps/<app>/scale-to-zero.yaml.
	helm lint --quiet platform/dev-envs/scale-to-zero --set host=lint.localhost,service=lint,port=80,deployments={lint}
	helm lint --quiet platform/dev-envs/scale-to-zero --set host=lint.localhost,service=lint,port=80,deployments={lint},method=cron
	@# A job, with the method the environments below don't use.
	helm lint --quiet platform/dev-envs/scale-to-zero --set 'host=lint.localhost,service=lint,port=80,deployments={lint},method=cron,jobs[0].podSelector=lint,jobs[0].deployments={lint}'
	@# An entry point, on the method that gives it an InterceptorRoute.
	helm lint --quiet platform/dev-envs/scale-to-zero --set 'host=lint.localhost,service=lint,port=80,deployments={lint},entryPoints[0].name=api,entryPoints[0].service=lint-api,entryPoints[0].port=8080,entryPoints[0].deployments={lint}'
	@# The dev-envs chart with the other values of its two settings too.
	helm lint --quiet platform/dev-envs --set scaleToZero.enabledByDefault=true,scaleToZero.defaultMethod=cron
	@# Each environment says enabled, disabled or nothing, and onDemand, cron
	@# or nothing for the scaling method. One that scales to
	@# zero needs an app with a scale-to-zero.yaml, which names its Service
	@# and Deployments. envs/<env>/scale-to-zero.yaml is from before
	@# scaleToZero existed, and nothing reads it any more. make env wrote
	@# route.backend then: it would keep the route on the interceptor, or
	@# off it, whatever scaleToZero says.
	@default=$$(sed -nE 's/^  enabledByDefault: *(true|false)$$/\1/p' platform/dev-envs/values.yaml); \
	  [ -n "$$default" ] || { echo "platform/dev-envs/values.yaml: scaleToZero.enabledByDefault must be true or false" >&2; exit 1; }; \
	  for f in $(wildcard envs/*/app.yaml); do \
	    case "$$f" in envs/pr-[0-9]*) echo "$$f: pr-<number> is the name of a pull request's preview (platform/dev-envs/previews.yaml). Rename the folder" >&2; exit 1;; esac; \
	    v=$$(sed -n 's/^scaleToZero: *//p' "$$f" | tr -d "\"'"); app=$$(sed -n 's/^app: *//p' "$$f"); \
	    case "$$v" in enabled|disabled|"") ;; *) echo "$$f: scaleToZero must be enabled or disabled, got '$$v'" >&2; exit 1;; esac; \
	    m=$$(sed -n 's/^scalingMethod: *//p' "$$f" | tr -d "\"'"); \
	    case "$$m" in onDemand|cron|"") ;; *) echo "$$f: scalingMethod must be onDemand or cron, got '$$m'" >&2; exit 1;; esac; \
	    if [ "$$v" = enabled ] || { [ -z "$$v" ] && [ "$$default" = true ]; }; then \
	      [ -f "apps/$$app/scale-to-zero.yaml" ] || { echo "$$f: scales to zero, but apps/$$app has no scale-to-zero.yaml. Add one, or set scaleToZero: disabled" >&2; exit 1; }; \
	    fi; \
	    [ ! -f "$$(dirname "$$f")/scale-to-zero.yaml" ] || { echo "$$(dirname "$$f")/scale-to-zero.yaml: no longer read. Set scaleToZero in app.yaml instead" >&2; exit 1; }; \
	    ! awk '/^[^ #]/ { route = /^route:/ } route && /^  backend:/ { found = 1 } END { exit !found }' "$$(dirname "$$f")/values.yaml" || \
	      { echo "$$(dirname "$$f")/values.yaml: remove route.backend. scaleToZero decides where the route goes" >&2; exit 1; }; \
	  done
	@# A route through the interceptor must wait longer than the interceptor
	@# holds a request during a cold start, or the request fails first.
	@readiness=$$(sed -n 's/^  readinessTimeout: *\([0-9]*\)s$$/\1/p' platform/keda-add-ons-http/values.yaml); \
	  for f in platform/dev-envs/interceptor-route.yaml $(wildcard envs/*/values.yaml); do \
	    t=$$(sed -n 's/^  timeout: *\([0-9]*\)s$$/\1/p' "$$f"); \
	    [ -z "$$t" ] || [ "$$t" -gt "$$readiness" ] || { echo "$$f: route timeout $${t}s must be longer than the interceptor's readinessTimeout, $${readiness}s" >&2; exit 1; }; \
	  done
	@for dir in $(dir $(KUSTOMIZATIONS)); do \
	  $(KUSTOMIZE) "$$dir" >/dev/null || { echo "$(KUSTOMIZE) $$dir failed" >&2; exit 1; }; done
	@for script in $(wildcard infra/eks/*.sh platform/*/*.sh demo/*.sh .githooks/*); do bash -n "$$script" || exit 1; done
	@# Every version is exact, with no "latest" and no range: a version that
	@# moves would change what a cluster runs without a commit.
	@bad=$$(grep -HE '^chartVersion:' $(PLATFORM_APPS) | grep -vE ':chartVersion: v?[0-9]+\.[0-9]+\.[0-9]+$$'; \
	  for f in $(PLATFORM_APPS); do grep -q '^chart:' "$$f" && ! grep -q '^chartVersion:' "$$f" && echo "$$f: chart without chartVersion"; done; \
	  grep -HnE '^ *version *= *"' infra/eks/*.tf | grep -vE '= *"[0-9]+\.[0-9]+\.[0-9]+"'; \
	  grep -HnE '^appVersion:' $(wildcard apps/*/chart/Chart.yaml) | grep -vE ': *"?[0-9]+\.[0-9]+\.[0-9]+"?$$'; \
	  grep -rHnE '(image:.*:latest|tag: *"?latest"?) *$$' platform apps envs --include='*.yaml'; \
	  grep -HnE 'https://' $(KUSTOMIZATIONS) | grep -vE '/v[0-9]+\.[0-9]+\.[0-9]+/'; \
	  awk 'toupper($$1) == "FROM" { i = 2; while ($$i ~ /^--/) i++; if (tolower($$(i + 1)) == "as") stage[$$(i + 2)] = 1; \
	    if (!($$i in stage) && ($$i !~ /:/ || $$i ~ /:latest$$/)) print FILENAME ": " $$0 }' $(wildcard apps/*/*/Dockerfile)); \
	  [ -z "$$bad" ] || { echo "$$bad" >&2; echo "Pin each of these to an exact version." >&2; exit 1; }
	@# EKS Auto Mode doesn't support another CNI, and it hides Karpenter.
	@! grep -Hn 'compute_config' infra/eks/*.tf || { echo "EKS Auto Mode (compute_config) isn't used here: Cilium and Karpenter replace it." >&2; exit 1; }
	@# Without these two settings, an ApplicationSet that briefly generates
	@# nothing deletes every Application and what it deployed. The one
	@# exception is the previews ApplicationSet: it must delete the preview
	@# of a closed pull request, and creates nothing but previews.
	@for f in $$(grep -rl '^kind: ApplicationSet' platform | grep -vx platform/dev-envs/previews.yaml); do \
	  grep -qE '^ +applicationsSync: create-update$$' "$$f" && grep -qE '^ +preserveResourcesOnDeletion: true$$' "$$f" || \
	  { echo "$$f: needs applicationsSync: create-update and preserveResourcesOnDeletion: true" >&2; exit 1; }; done
	@# Without this, an ApplicationSet turns automated sync back on when
	@# someone turns it off by hand to try a change.
	@for f in $$(grep -rl '^kind: ApplicationSet' platform); do \
	  grep -qE '^ +- /spec/syncPolicy/automated$$' "$$f" || \
	  { echo "$$f: needs ignoreApplicationDifferences on /spec/syncPolicy/automated" >&2; exit 1; }; done
	@# Without Argo CD's tracking annotation, deleting an environment's
	@# Application leaves its namespace behind. It must name the Application,
	@# which has the same name as its namespace.
	@for f in platform/dev-envs/applicationset.yaml platform/dev-envs/previews.yaml; do \
	  awk '/^ +name: \047env-/ && app == "" { app = $$0; sub(/^[^:]*: */, "", app) } \
	    /^ +argocd\.argoproj\.io\/tracking-id:/ { id = $$0; sub(/^[^:]*: */, "", id) } \
	    END { gsub(/\047/, "", app); gsub(/\047/, "", id); want = app ":/Namespace:" app "/" app; \
	      if (app == "" || id != want) { print FILENAME ": the namespace needs the annotation argocd.argoproj.io/tracking-id: " want > "/dev/stderr"; exit 1 } }' "$$f" || exit 1; done
	@# Each dev environment as Argo CD renders it (RENDERED_CHECKS above).
	@set -o pipefail; default=$$(sed -nE 's/^  enabledByDefault: *(true|false)$$/\1/p' platform/dev-envs/values.yaml); \
	method=$$(sed -nE 's/^  defaultMethod: *(onDemand|cron)$$/\1/p' platform/dev-envs/values.yaml); \
	for dir in $(dir $(wildcard envs/*/app.yaml)); do \
	  env=$$(basename "$$dir"); app=$$(sed -n 's/^app: *//p' "$${dir}app.yaml"); v=$$(sed -n 's/^scaleToZero: *//p' "$${dir}app.yaml" | tr -d "\"'"); \
	  m=$$(sed -n 's/^scalingMethod: *//p' "$${dir}app.yaml" | tr -d "\"'"); m=$${m:-$$method}; \
	  stz=""; route=""; if [ "$$v" = enabled ] || { [ -z "$$v" ] && [ "$$default" = true ]; }; then stz=1; \
	    if [ "$$m" = onDemand ]; then route="-f platform/dev-envs/interceptor-route.yaml"; fi; fi; \
	  { helm template "$$app" "apps/$$app/chart" $$route -f "$${dir}values.yaml" --set "environment=$$env,host=$$env.lint.localhost" && \
	    { [ -z "$$stz" ] || { echo "---"; helm template scale-to-zero platform/dev-envs/scale-to-zero -f "apps/$$app/scale-to-zero.yaml" --set "method=$$m,host=$$env.lint.localhost"; }; }; } | \
	  awk -v env="$$dir" $(RENDERED_CHECKS) || exit 1; \
	done
	@# A preview of a pull request as Argo CD renders it: the app that
	@# previews.yaml names, which must be able to scale to zero, on demand,
	@# with the route through the interceptor and no values of its own.
	@set -o pipefail; f=platform/dev-envs/previews.yaml; \
	  app=$$(sed -n 's|^ *path: apps/\(.*\)/chart$$|\1|p' "$$f"); \
	  stz=$$(sed -n 's|^ *- \.\./\.\./\.\./apps/\(.*\)/scale-to-zero\.yaml$$|\1|p' "$$f"); \
	  [ -n "$$app" ] && [ "$$app" = "$$stz" ] || { echo "$$f: the chart and scale-to-zero.yaml must be from the same app in apps/, got '$$app' and '$$stz'" >&2; exit 1; }; \
	  [ -f "apps/$$app/scale-to-zero.yaml" ] || { echo "$$f: previews scale to zero, but apps/$$app has no scale-to-zero.yaml" >&2; exit 1; }; \
	  { helm template "$$app" "apps/$$app/chart" -f platform/dev-envs/interceptor-route.yaml --set "environment=pr-1,host=pr-1.lint.localhost,imageTag=lint" && \
	    echo "---" && helm template scale-to-zero platform/dev-envs/scale-to-zero -f "apps/$$app/scale-to-zero.yaml" --set "method=onDemand,host=pr-1.lint.localhost"; } | \
	  awk -v env="$$f" $(RENDERED_CHECKS)
	@# The previews ApplicationSet deploys the pull requests with a label,
	@# and the workflow builds their images for the same label. With two
	@# different labels, a preview would wait for images that are never built.
	@label=$$(awk 'list && /^ +- / { sub(/^ +- */, ""); print } { list = /^ +labels:$$/ }' platform/dev-envs/previews.yaml); \
	  used=$$(grep -oE "(labels\.\*\.name, |label\.name == )'[^']*'" .github/workflows/qna-board-preview.yaml | sed "s/.*'\(.*\)'/\1/" | sort -u); \
	  [ -n "$$label" ] && [ "$$used" = "$$label" ] || { echo ".github/workflows/qna-board-preview.yaml: builds images for the label '$$(echo $$used)', but platform/dev-envs/previews.yaml deploys '$$label'" >&2; exit 1; }
	@DOMAIN='$(DOMAIN)' .githooks/check-private.sh
	@$(call check_value,platform/eks/karpenter/values.yaml,clusterName,$(CLUSTER_NAME))
	@$(call check_value,platform/eks/karpenter/values.yaml,interruptionQueue,$(CLUSTER_NAME)-karpenter)
	@$(call check_value,platform/eks/dev-nodepool/ec2nodeclass.yaml,role,$(CLUSTER_NAME)-karpenter-node)
	@$(call check_value,platform/eks/dev-nodepool/ec2nodeclass.yaml,karpenter.sh/discovery,$(CLUSTER_NAME))
	@$(call check_value,platform/eks/dev-nodepool/ec2nodeclass.yaml,alias,$(KARPENTER_AMI_ALIAS))
	@$(call check_value,platform/gateway/values.yaml,argocdPrefix,$(ARGOCD_PREFIX))
	@$(call check_value,platform/eks/external-secrets/values.yaml,region,$(AWS_REGION))
	@$(call check_value,platform/eks/external-secrets/values.yaml,prefix,/$(CLUSTER_NAME)/)
	@$(call check_value,platform/dns/external-dns/values.yaml,txtOwnerId,$(CLUSTER_NAME))
