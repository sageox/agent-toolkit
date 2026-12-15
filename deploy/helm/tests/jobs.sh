#!/usr/bin/env bash
# Rendered-output test for the job CronJobs. Run it directly, or from CI:
#
#   deploy/helm/tests/jobs.sh
#
# It asserts on rendered YAML rather than on the template, because the failure this
# guards against is absence: a job that renders nothing looks exactly like an agent that
# declared none.
set -euo pipefail

chart="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
values="$chart/examples/two-agents.values.yaml"

rendered=""
fail() {
  printf 'jobs.sh: %s\n' "$1" >&2
  exit 1
}
present() { grep -qF -- "$1" <<<"$rendered" || fail "expected in rendered output: $1"; }
absent() { grep -qF -- "$1" <<<"$rendered" && fail "unexpected in rendered output: $1"; return 0; }
counted() {
  local want="$1" needle="$2" got
  got=$(grep -cF -- "$needle" <<<"$rendered" || true)
  [ "$got" = "$want" ] || fail "expected $want × '$needle', found $got"
}
matched() {
  local want="$1" pattern="$2" got
  got=$(grep -cE -- "$pattern" <<<"$rendered" || true)
  [ "$got" = "$want" ] || fail "expected $want lines matching /$pattern/, found $got"
}

render() {
  rendered=$(helm template agents "$chart" --values "$values" \
    --show-only templates/cronjob.yaml "$@")
}
refuses() {
  local why="$1" want="$2" out
  shift 2
  out=$(helm template agents "$chart" --values "$values" "$@" 2>&1) \
    && fail "expected a refusal: $why"
  grep -qF "$want" <<<"$out" || fail "refused for the wrong reason: $why"
}
dispatcher_account_from() {
  local yaml="$1" account
  account=$(awk '/^kind: ServiceAccount$/{found=1;next} found && /^  name:/{print $2;exit}' <<<"$yaml")
  [ -n "$account" ] || fail 'rendered dispatcher has no ServiceAccount name'
  printf '%s\n' "$account"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A chart is commonly copied into a consumer's infra tree without this repository's docs.
# Every job-contract/external-jobs link must therefore stay absolute and version-pinned.
copied_chart="$work/copied-chart"
cp -R "$chart" "$copied_chart"
readme="$copied_chart/README.md"
if grep -Eq '\.\./\.\./docs/(job-contract|external-jobs)\.md' "$readme"; then
  fail 'copied chart README contains a repository-relative job documentation link'
fi
# The exact multiset, not a total plus the set of distinct values: `external-jobs.md` is
# linked twice, so a count alone still passes when one of those two is replaced by a copy
# of another pinned link. Matched at any tag rather than at this release's, so a link left
# behind on the previous one is reported as the stale link it is.
release_docs='https://github.com/sageox/agent-toolkit/blob/v0.13.0/docs'
expected=$(printf '%s\n' \
  "$release_docs/external-jobs.md" \
  "$release_docs/external-jobs.md" \
  "$release_docs/external-jobs.md#structured-answers" \
  "$release_docs/job-contract.md#structured-work-events-schema-1" \
  "$release_docs/job-contract.md#what-a-body-finds-on-disk" | sort)
# Assigned rather than piped into the comparison: under `pipefail` a `grep` that matches
# nothing fails the assignment, and `set -e` would then kill the script before the
# assertion below could name what was wrong.
found=$(grep -oE 'https://github\.com/sageox/agent-toolkit/blob/[^/]+/docs/(job-contract|external-jobs)\.md(#[^)[:space:]]+)?' "$readme" | sort) || found=''
[ "$found" = "$expected" ] || fail "pinned job documentation links in the copied chart README do not match the release:
$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$found") | sed 's/^/  /')"

# Four declared jobs across two agents: one scheduled, one on-request, one parked, and one
# whose body is a prompt.
render

absent 'name: AGENT_WORK_EVENTS'
counted 2 "kind: CronJob"
# Anchored, because a separator swallowed into the end of the preceding line still reads as
# `---` to a substring search while collapsing both objects into one document — of which
# only the last would ever be applied.
matched 2 "^---$"
present "name: agents-harry-shift"
present "name: agents-ida-sweep"
# An on-request job declares no schedule and so renders no scheduled object.
absent "inbox"
# Neither does a job whose body is a prompt, and this one does declare a schedule: the
# gateway holds that clock in its own process, and the CronJob this would otherwise render
# would exec `job run daily-digest` against a job that has no command to run.
absent "daily-digest"

# The mirror still has to carry it — and refuse the three shapes that would make it a lie: a
# prompt job stating a budget nothing here bounds, one naming a worker for a Pod that is
# never rendered, and a mirrored `prompt: false`, which would read as a declaration that
# this job is not one.
refuses 'a mirrored prompt job with a budget' 'budget' \
  --set 'agents.harry.jobs[2].budget.wallClockMs=1000' \
  --set 'agents.harry.jobs[2].budget.deadlineHeadroomMs=1000'
# With a dispatcher, because without one validate.yaml refuses the worker first, for a
# reason that has nothing to do with the prompt body — and with one, these values used to
# render clean and drop the worker without a word.
refuses 'a mirrored prompt job with a worker' "at '/agents/harry/jobs/2/worker': false schema" \
  --set 'agents.harry.dispatcher.tokenSecret=dispatcher-token' \
  --set 'agents.harry.jobs[2].worker.serviceAccountName=task-worker'
refuses 'a mirrored prompt job marked false' 'prompt' --set 'agents.harry.jobs[2].prompt=false'

# A shared claim mounted inside the bundle. The runtime cannot see this one — a mount point
# is an ordinary directory to `realpath`, so the prompt file is genuinely inside the agent
# directory — which is why the refusal has to be here, where the mount is made.
shared=(--set 'agents.harry.sharedVolumes[0].name=shared'
        --set 'agents.harry.sharedVolumes[0].claimName=team-share')
refuses 'a shared claim mounted over the bundle' 'inside that agent'"'"'s own bundle directory' \
  "${shared[@]}" --set 'agents.harry.sharedVolumes[0].mountPath=/agents/harry/shared'
refuses 'a shared claim mounted at the bundle root' 'inside that agent'"'"'s own bundle directory' \
  "${shared[@]}" --set 'agents.harry.sharedVolumes[0].mountPath=/agents/harry/'
# And anywhere else still renders, mounted in both the Deployment and the scheduled Pods.
# Counted: the `stage-config` init container mounts the claim too, so `present` alone would
# pass with the main container's mount gone.
for template in deployment cronjob; do
  rendered=$(helm template agents "$chart" --values "$values" "${shared[@]}" \
    --set 'agents.harry.sharedVolumes[0].mountPath=/srv/shared' --show-only "templates/$template.yaml")
  counted 2 'mountPath: "/srv/shared"'
done

present 'schedule: "0 */4 * * 1-5"'
present 'timeZone: "America/New_York"'
present 'schedule: "0 3 * * 0"'
present 'timeZone: "UTC"'

# The deadline is the budget plus its headroom, in whole seconds: 1800000 + 300000, and
# 3600000 + 300000.
counted 1 "activeDeadlineSeconds: 2100"
counted 1 "activeDeadlineSeconds: 3900"

# The hard switch parks exactly the job that declared it.
counted 1 "suspend: true"
counted 1 "suspend: false"

# Single-flight and no platform retry, on every rendered job.
counted 2 "concurrencyPolicy: Forbid"
counted 2 "backoffLimit: 0"
counted 2 "restartPolicy: Never"

# The host runs, never the body: it reads the job's own argv from the bundle and owns the
# rest of the envelope. The trigger is stamped by the door, so a scheduled object may only
# ever claim `schedule`.
present "- job"
present "- run"
present '- "shift"'
present "- --trigger"
counted 2 "- schedule"
present "- --bundle"
present "- /agents/harry"
present "- --secrets"
counted 2 "- /mnt/secrets-store"
# Nothing in the rendered object names the job body — that stays in the manifest.
absent "runner/"

present "mountPath: /mnt/secrets-store"

# `/agents` is this Pod's own, never the agent's `ReadWriteOnce` claim. A job Pod that
# mounted the claim could only attach where the Deployment Pod already ran; on any other
# node it sat in `Init:0/1` behind a `Multi-Attach` event until its deadline killed it, and
# its logs were empty because the body never started.
counted 2 "emptyDir: {}"
absent "claimName: agents-harry"
absent "claimName: agents-ida"
# And nothing pins a job Pod anywhere, which is what a job that needs no claim buys: it
# runs on whichever node has room, whatever the agent Pod is doing.
absent "name: checkouts"
absent "podAffinity"
absent "workspace/ox-data"

# The Deployment keeps the claim. Its `/agents` holds the cursors, local memory, checkouts
# and indexes the contract calls durable, so gating the mount on the wrong side of `.job`
# would lose every one of them on the next rollout and render just as cleanly.
rendered=$(helm template agents "$chart" --values "$values" --show-only templates/deployment.yaml)
present "claimName: agents-harry"
present "claimName: agents-ida"
absent "emptyDir"
absent 'name: AGENT_WORK_EVENTS'

# Work events reach both CLI hosts, only for the agent that opted in. This includes
# local CronJobs, which otherwise have no env stanza at all.
for template in deployment cronjob; do
  rendered=$(helm template agents "$chart" --values "$values" \
    --set agents.harry.workEvents=true --show-only "templates/$template.yaml")
  counted 1 'name: AGENT_WORK_EVENTS'
  if ! grep -A1 -F 'name: AGENT_WORK_EVENTS' <<<"$rendered" | grep -qF 'value: "1"'; then
    fail "work events must use the runtime's exact opt-in value in $template"
  fi
  rendered=$(helm template agents "$chart" --values "$values" \
    --set agents.harry.workEvents=false --show-only "templates/$template.yaml")
  absent 'name: AGENT_WORK_EVENTS'
done
refuses "a string workEvents value" "workEvents" \
  --set-string agents.harry.workEvents=false

# Checkout-only deployments must keep the index excluded, including on older ox images.
render --set agents.harry.persistence.jobCheckouts=true
absent "workspace/ox-data"
counted 2 "name: checkouts"
present "mountPath: /agents/harry/workspace/repos"
present "subPath: harry/workspace/repos"
matched 1 "claimName: agents-harry$"
# Read-only, and said on the mount. The agent fast-forwards that tree at every start, so a
# body writing there is a second writer on a tree it does not own — and `ox` pointed at a
# writable index deletes the store the moment it reads one as corrupt.
if ! grep -A2 -F "mountPath: /agents/harry/workspace/repos" <<<"$rendered" | grep -qF "readOnly: true"; then
  fail "the checkouts mount must be read-only"
fi
# Not on the claim reference, though: the kubelet creates a missing `subPath` directory
# through it, and an agent that has never had a repos.conf has no `workspace/repos` yet.
if grep -A2 -E "claimName: agents-harry$" <<<"$rendered" | grep -qF "readOnly"; then
  fail "the checkouts claim reference must not be read-only"
fi

# The claim is ReadWriteOnce, so the Pod has to land where the agent Pod already holds it.
# Required and not preferred: a Pod scheduled elsewhere waits behind a `Multi-Attach` event
# with empty logs, and `DoesNotExist` keeps another job Pod of the same agent — which
# carries the same selector labels — from standing in for the Deployment's.
counted 1 "podAffinity:"
present "requiredDuringSchedulingIgnoredDuringExecution:"
absent "preferredDuringSchedulingIgnoredDuringExecution:"
present "topologyKey: kubernetes.io/hostname"
present "operator: DoesNotExist"
present "key: agent-toolkit/job"

# `/agents` is still each job Pod's own `emptyDir` — the run stages its bundle there, and
# the claim it now reads supplies one directory inside that tree and nothing else. ida sets
# nothing, so this is per agent and not a release-wide flip.
counted 2 "emptyDir: {}"
rendered=$(helm template agents "$chart" --values "$values" \
  --set agents.harry.persistence.jobCheckouts=true --show-only templates/deployment.yaml)
absent "name: checkouts"
absent "podAffinity"

# Index sharing also needs the checkout and the same-node affinity. The two directories
# share one claim reference; neither mount exposes the agent's cursors or memory vault.
for checkouts in false true; do
  render --set agents.harry.persistence.jobCodeIndex=true \
    --set agents.harry.persistence.jobCheckouts="$checkouts"
  counted 3 "name: checkouts"
  matched 1 "claimName: agents-harry$"
  counted 2 "emptyDir: {}"
  counted 1 "podAffinity:"
  present "requiredDuringSchedulingIgnoredDuringExecution:"
  absent "preferredDuringSchedulingIgnoredDuringExecution:"
  present "topologyKey: kubernetes.io/hostname"
  present "key: agent-toolkit/job"
  present "operator: DoesNotExist"
  matched 2 '^ *subPath: harry/workspace/(repos|ox-data)$'
  matched 2 '^ *subPath:'
  absent "/agents/ida/workspace"
  for directory in repos ox-data; do
    present "mountPath: /agents/harry/workspace/$directory"
    if ! grep -A2 -F "mountPath: /agents/harry/workspace/$directory" <<<"$rendered" | grep -qF "readOnly: true"; then
      fail "the $directory mount must be read-only"
    fi
  done
  if grep -A2 -E "claimName: agents-harry$" <<<"$rendered" | grep -qF "readOnly"; then
    fail "the shared claim reference must not be read-only"
  fi
done
render --set agents.harry.persistence.jobCodeIndex=true \
  --set agents.harry.persistence.existingClaim=warm-agent
present "claimName: warm-agent"
absent "claimName: agents-harry"
rendered=$(helm template agents "$chart" --values "$values" \
  --set agents.harry.persistence.jobCodeIndex=true --show-only templates/deployment.yaml)
absent "name: checkouts"
absent "workspace/ox-data"
absent "podAffinity"
present "claimName: agents-harry"

# Every scheduled Pod stages its own bundle, into the `emptyDir` above. One that waited on
# the Deployment to have gone first would lose its run on a fresh install, and nothing
# retries it.
render
counted 2 "name: stage-config"
present 'dest="/agents/harry/${file#$stage/}"'
present 'dest="/agents/ida/${file#$stage/}"'
present "name: agent-harry-bundle"
# `repos.conf` goes only once the ConfigMap has stopped supplying one — never up front,
# which is a window where a configured agent starts and reads no repositories.
present '[ -e /config/repos.conf ] || rm -f /agents/harry/repos.conf'
matched 0 '^ *rm -f /agents/harry/repos\.conf$'

# A budget that is not a whole number of seconds rounds up. Rounding down would spend the
# headroom the declaration reserved for a job's closing writes.
render --set agents.harry.jobs[0].budget.wallClockMs=1800001
counted 1 "activeDeadlineSeconds: 2101"

# Without the knob no rendered Pod mounts a token, which is the only credential in-cluster
# API auth has.
render
counted 2 "automountServiceAccountToken: false"

# `automountJobToken` reaches the job Pods of the agent that set it, and no further: ida
# shares the release and keeps its false.
render --set agents.harry.serviceAccount.automountJobToken=true
counted 1 "automountServiceAccountToken: true"
counted 1 "automountServiceAccountToken: false"

# And reaches neither other object, with both agents asking. The Deployment is the property
# the knob's name is protecting — its Pod runs an LLM over untrusted channel text. The
# ServiceAccount stays false too, and a Pod spec that states this field wins over it, which
# is what keeps the token on the job Pods and off anything else naming that identity.
# One set of flags for both renders, so the guard is provably reading the release that
# turned the token on rather than a differently-spelled one that never did.
both=(--set agents.harry.serviceAccount.automountJobToken=true
      --set agents.ida.serviceAccount.automountJobToken=true)
render "${both[@]}"
counted 2 "automountServiceAccountToken: true"
for template in deployment serviceaccount; do
  rendered=$(helm template agents "$chart" --values "$values" "${both[@]}" \
    --show-only "templates/$template.yaml")
  counted 2 "automountServiceAccountToken: false"
  absent "automountServiceAccountToken: true"
done

# A credential only a job needs, kept off the Pod that runs the brain. This is the one
# assertion here about a boundary rather than a rendering, and the boundary is an absence —
# which is what nothing on a cluster reports. A chart that mounted the job source in both
# places would render valid YAML, pass every other check in this file, and put a write
# credential beside a prompt-injection surface.
split="$work/split.yaml"
cat > "$split" <<'YAML'
agents:
  harry:
    secrets: { kubernetesSecret: agent-harry, csi: { secretProviderClass: "" } }
    jobSecrets: { kubernetesSecret: agent-harry-job, csi: { secretProviderClass: "" } }
YAML

# Anchored: `agent-harry` is a prefix of `agent-harry-job`, so an unanchored absence check
# would read the job's own secret as the agent's and pass on the very rendering it refuses.
rendered=$(helm template agents "$chart" --values "$values" --values "$split" \
  --show-only templates/deployment.yaml)
matched 1 "secretName: agent-harry$"
matched 0 "secretName: agent-harry-job$"
# Not the volume, not the mount, not the flag. The Deployment Pod is the one that runs an
# LLM over untrusted channel text; every one of these reaching it is the finding.
absent "job-secrets"
absent "/mnt/job-secrets-store"

# The job Pod mounts both: its own source *and* the agent's. Additive rather than a swap,
# because the job process still resolves the agent's credentials for its status post and its
# kill switch — and both of those swallow a resolve failure, so a swap would disarm a switch
# and lose a report with nothing but a note on the stdout of a Pod nobody reads.
rendered=$(helm template agents "$chart" --values "$values" --values "$split" \
  --show-only templates/cronjob.yaml)
matched 1 "secretName: agent-harry-job$"
matched 1 "secretName: agent-harry$"
present "mountPath: /mnt/job-secrets-store"
present "mountPath: /mnt/secrets-store"

# The flag, because the mount alone resolves nothing: `job run` searches the job directory
# only when told to, and the order is what makes the job source win.
present "- --job-secrets"
present "- /mnt/job-secrets-store"
present "- --secrets"

# ida splits nothing and is unchanged, so this is per agent and not a release-wide flip.
# Two occurrences across both CronJobs — harry's volume and harry's mount — and none of
# them ida's.
matched 1 "secretName: agent-ida$"
counted 2 "name: job-secrets"

# Absent, every Pod mounts what it always did and no flag appears.
rendered=$(helm template agents "$chart" --values "$values")
counted 0 "job-secrets"
for template in deployment cronjob; do
  rendered=$(helm template agents "$chart" --values "$values" --show-only "templates/$template.yaml")
  matched 1 "secretName: agent-harry$"
done

# A source no Pod mounts. `jobSecrets` reaches the CronJob Pods this chart renders and
# nothing else, so an agent with no schedule has moved no credential while reading as though
# it had.
unmounted="$work/unmounted.yaml"
cat > "$unmounted" <<'YAML'
agents:
  ida:
    jobs:
      - slug: inbox
        suspend: false
        trigger: { schedules: [], timezone: UTC }
        budget: { wallClockMs: 600000, deadlineHeadroomMs: 300000 }
    jobSecrets: { kubernetesSecret: ida-job, csi: { secretProviderClass: "" } }
YAML
refuses "jobSecrets on an agent with no schedule" \
  "ida: jobSecrets is mounted by scheduled job Pods only, and this agent declares no schedule" \
  --values "$unmounted"

# Two sources, two classes — and a name is still an object this chart creates, so both go
# through the same collision check, including against each other.
csi="$work/csi.yaml"
cat > "$csi" <<'YAML'
agents:
  harry:
    secrets: { kubernetesSecret: "", csi: { secretProviderClass: harry-agent, provider: aws } }
    jobSecrets: { kubernetesSecret: "", csi: { secretProviderClass: harry-job, provider: aws } }
YAML
rendered=$(helm template agents "$chart" --values "$values" --values "$csi" \
  --show-only templates/secretproviderclass.yaml)
counted 2 "kind: SecretProviderClass"
present "name: harry-agent"
present "name: harry-job"

refuses "one agent creating one class from both its sources" \
  "harry/secrets and harry/jobSecrets would both create a SecretProviderClass named harry-agent" \
  --values "$csi" --set agents.harry.jobSecrets.csi.secretProviderClass=harry-agent


# External schedules are launchers: they retain admission credentials, but receive no
# task credentials, mutable checkout, or Kubernetes token. One dispatcher serves all jobs.
refuses "external worker below the supported Kubernetes floor" \
  "harry/shift: external worker requires Kubernetes 1.34 or newer" \
  --kube-version 1.33.0 \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
render --kube-version 1.33.0
counted 2 'kind: CronJob'

# THE FLOOR ON A REAL CLUSTER. Every managed distribution reports its GitVersion with a
# build suffix, which semver reads as a prerelease; the cases above use bare versions and
# so cannot tell a working floor from one that refuses every cluster it is meant to admit.
refuses "external worker below the floor on a managed distribution" \
  "harry/shift: external worker requires Kubernetes 1.34 or newer" \
  --kube-version v1.33.9-eks-bca9cf6 \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'

render --kube-version v1.34.9-eks-bca9cf6 \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
counted 2 'kind: CronJob'

render --kube-version 1.34.0 \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set agents.harry.workEvents=true \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker' \
  --set 'agents.harry.jobs[0].worker.secrets.TASK_TOKEN.name=task-credentials' \
  --set 'agents.harry.jobs[0].worker.secrets.TASK_TOKEN.key=token' \
  --set agents.harry.jobSecrets.kubernetesSecret=old-job-secrets \
  --set agents.harry.jobSecrets.csi.secretProviderClass= \
  --set agents.harry.persistence.jobCheckouts=true \
  --set agents.harry.persistence.jobCodeIndex=true \
  --set agents.harry.serviceAccount.automountJobToken=true
present 'name: AGENT_JOB_DISPATCHER_URL'
present 'name: AGENT_JOB_REQUEST_ID'
counted 1 'name: AGENT_WORK_EVENTS'
absent 'task-credentials'
absent 'old-job-secrets'
absent 'mountPath: /agents/harry/workspace/repos'
absent 'mountPath: /agents/harry/workspace/ox-data'
absent 'name: checkouts'
absent 'podAffinity:'
absent 'automountServiceAccountToken: true'

# The value comes from the Job controller's UID label, not the launcher's Pod UID. Every
# replacement Pod for one Job therefore presents the same dispatcher request identity.
printf '%s\n' "$rendered" >"$work/external-cronjob.yaml"
if ! pnpm --filter @sageox/agent-toolkit-core exec node --input-type=module \
  - "$work/external-cronjob.yaml" <<'NODE'
import { readFileSync } from "node:fs";
import { parseAllDocuments } from "yaml";

const cronJobs = parseAllDocuments(readFileSync(process.argv[2], "utf8"))
  .map((document) => document.toJS())
  .filter((resource) => resource?.kind === "CronJob");
const launchers = cronJobs.flatMap((resource) => {
  const pod = resource.spec.jobTemplate.spec.template.spec;
  const requestId = pod.containers.flatMap((container) => container.env ?? [])
    .find((entry) => entry.name === "AGENT_JOB_REQUEST_ID");
  return requestId ? [{ pod, requestId }] : [];
});
if (launchers.length !== 1) throw new Error("expected one external scheduled launcher");
if (launchers[0].requestId?.valueFrom?.fieldRef?.fieldPath
  !== "metadata.labels['batch.kubernetes.io/controller-uid']") {
  throw new Error("scheduled launcher request identity is not the owning Job UID");
}
if (launchers[0].pod.automountServiceAccountToken !== false) {
  throw new Error("external scheduled launcher must not mount a Kubernetes token");
}
NODE
then
  fail 'external scheduled launcher identity is invalid'
fi

rendered=$(helm template agents "$chart" --values "$values" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker' \
  --set 'agents.harry.sharedVolumes[0].name=shared-state' \
  --set 'agents.harry.sharedVolumes[0].mountPath=/shared' \
  --set 'agents.harry.sharedVolumes[0].claimName=shared-state' \
  --show-only templates/dispatcher.yaml)
counted 1 'kind: Deployment'
absent 'mountPath: /mnt/secrets-store'
absent 'mountPath: /mnt/job-secrets-store'
absent 'name: shared-state'

# Assert relationships on parsed resources. Independent substring checks cannot prove that
# a Role verb belongs to the intended resource or that a container mount exists in its Pod.
printf '%s\n' "$rendered" >"$work/dispatcher.yaml"
if ! pnpm --filter @sageox/agent-toolkit-core exec node --input-type=module \
  - "$work/dispatcher.yaml" <<'NODE'
import { readFileSync } from "node:fs";
import { parseAllDocuments } from "yaml";

const resources = parseAllDocuments(readFileSync(process.argv[2], "utf8"))
  .map((document) => document.toJS())
  .filter(Boolean);
const find = (kind) => resources.find((resource) => resource.kind === kind);
const serviceAccount = find("ServiceAccount");
const deployment = find("Deployment");
const role = find("Role");

if (!serviceAccount?.metadata?.name) throw new Error("dispatcher ServiceAccount has no name");
if (deployment?.spec?.template?.spec?.serviceAccountName !== serviceAccount.metadata.name) {
  throw new Error("dispatcher Deployment does not use its ServiceAccount");
}

const pod = deployment.spec.template.spec;
const volumes = new Set((pod.volumes ?? []).map((volume) => volume.name));
for (const container of [...(pod.initContainers ?? []), ...(pod.containers ?? [])]) {
  for (const mount of container.volumeMounts ?? []) {
    if (!volumes.has(mount.name)) {
      throw new Error(`${container.name} mount ${mount.name} has no declared volume`);
    }
  }
}

const expectedRules = [
  { apiGroups: [""], resources: ["secrets"], verbs: ["create"] },
  { apiGroups: [""], resources: ["configmaps"], verbs: ["get", "list", "create", "update", "delete"] },
  { apiGroups: ["batch"], resources: ["jobs"], verbs: ["get", "create", "delete"] },
  { apiGroups: [""], resources: ["pods"], verbs: ["get", "list"] },
];
if ((role?.rules ?? []).length !== expectedRules.length) {
  throw new Error("dispatcher Role grants an unexpected number of rules");
}
for (const expected of expectedRules) {
  const rule = role?.rules?.find((candidate) =>
    JSON.stringify(candidate.resources) === JSON.stringify(expected.resources));
  if (JSON.stringify(rule?.verbs) !== JSON.stringify(expected.verbs)
    || JSON.stringify(rule?.apiGroups) !== JSON.stringify(expected.apiGroups)) {
    throw new Error(`dispatcher Role rule for ${expected.resources[0]} is incorrect`);
  }
}
NODE
then
  fail 'dispatcher resource relationships are invalid'
fi

# Workers and their dispatcher are scheduled where the agent's own Pods are (#151): the
# chart's top-level nodeSelector and tolerations reach the dispatcher Deployment and, through
# profiles.json, every worker Job it creates. Unset, neither appears.
placed=(--set agents.harry.dispatcher.tokenSecret=dispatcher-auth
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
  --show-only templates/dispatcher.yaml)
rendered=$(helm template agents "$chart" --values "$values" "${placed[@]}" \
  --set nodeSelector.pool=agents \
  --set 'tolerations[0].key=dedicated' --set 'tolerations[0].operator=Equal' \
  --set 'tolerations[0].value=agents' --set 'tolerations[0].effect=NoSchedule')
printf '%s\n' "$rendered" >"$work/dispatcher-placed.yaml"
if ! pnpm --filter @sageox/agent-toolkit-core exec node --input-type=module \
  - "$work/dispatcher-placed.yaml" <<'NODE'
import { readFileSync } from "node:fs";
import { parseAllDocuments } from "yaml";

const resources = parseAllDocuments(readFileSync(process.argv[2], "utf8"))
  .map((document) => document.toJS()).filter(Boolean);
const pod = resources.find((resource) => resource.kind === "Deployment").spec.template.spec;
const profiles = JSON.parse(resources.find((resource) => resource.data?.["profiles.json"]).data["profiles.json"]);
const toleration = [{ key: "dedicated", operator: "Equal", value: "agents", effect: "NoSchedule" }];
// Helm sorts map keys, so compare canonically rather than in insertion order.
const canon = (v) => Array.isArray(v) ? v.map(canon)
  : v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, canon(v[k])])) : v;
const same = (a, b) => JSON.stringify(canon(a)) === JSON.stringify(canon(b));
if (!same(pod.nodeSelector, { pool: "agents" }) || !same(pod.tolerations, toleration)) {
  throw new Error("dispatcher Deployment is not placed with the agent");
}
const worker = Object.values(profiles)[0];
if (!same(worker?.nodeSelector, { pool: "agents" }) || !same(worker?.tolerations, toleration)
  || worker?.serviceAccountName !== "task-worker") {
  throw new Error("worker profile does not carry the agent's placement");
}
NODE
then
  fail 'dispatcher and worker placement is invalid'
fi
rendered=$(helm template agents "$chart" --values "$values" "${placed[@]}")
absent 'nodeSelector'
absent 'tolerations'

refuses "worker without dispatcher" \
  "harry/shift: external worker requires dispatcher.tokenSecret" \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
refuses "worker sharing the gateway identity" \
  "harry/shift: worker must use a separate ServiceAccount from the gateway" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=agents-harry'

# Isolation covers every agent in a release, including externally managed accounts.
refuses "worker sharing another gateway identity" \
  "harry/shift: worker must use a separate ServiceAccount from the gateway" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=agents-ida'
for secret in agent-ida ida-dispatcher-auth ida-job-secrets; do
  refuses "worker sharing another agent's $secret secret" \
    "harry/shift: worker secret TASK_TOKEN ($secret) must be separate from gateway, dispatcher, and scheduled-job secrets" \
    --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
    --set agents.ida.dispatcher.tokenSecret=ida-dispatcher-auth \
    --set agents.ida.jobSecrets.kubernetesSecret=ida-job-secrets \
    --set agents.ida.jobSecrets.csi.secretProviderClass= \
    --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker' \
    --set "agents.harry.jobs[0].worker.secrets.TASK_TOKEN.name=$secret" \
    --set 'agents.harry.jobs[0].worker.secrets.TASK_TOKEN.key=token'
done
rendered=$(helm template agents "$chart" --values "$values" \
  --set agents.ida.dispatcher.tokenSecret=ida-dispatcher-auth --show-only templates/dispatcher.yaml)
broken_dispatcher=${rendered/kind: ServiceAccount/kind: MissingServiceAccount}
if diagnostic=$(dispatcher_account_from "$broken_dispatcher" 2>&1); then
  fail 'dispatcher account extraction accepted a render without a ServiceAccount'
fi
[ "$diagnostic" = 'jobs.sh: rendered dispatcher has no ServiceAccount name' ] \
  || fail 'dispatcher account extraction failed without its specific diagnostic'
dispatcher_account=$(dispatcher_account_from "$rendered")
refuses "worker sharing another dispatcher identity" \
  "harry/shift: worker must not use the dispatcher ServiceAccount" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set agents.ida.dispatcher.tokenSecret=ida-dispatcher-auth \
  --set "agents.harry.jobs[0].worker.serviceAccountName=$dispatcher_account"
refuses "gateway sharing another dispatcher identity" \
  "harry: gateway must not use the dispatcher ServiceAccount $dispatcher_account" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set agents.ida.dispatcher.tokenSecret=ida-dispatcher-auth \
  --set "agents.harry.serviceAccount.name=$dispatcher_account"

# Fail at chart validation, before a profile can crash the dispatcher at startup.
for resource in 'cpu=1' 'requests.cpu=1' 'limits.memory=128'; do
  case "$resource" in
    cpu=1) want="additional properties 'cpu' not allowed" ;;
    requests.cpu=1) want="at '/agents/harry/jobs/0/worker/resources/requests/cpu': got number, want string" ;;
    limits.memory=128) want="at '/agents/harry/jobs/0/worker/resources/limits/memory': got number, want string" ;;
  esac
  refuses "invalid worker resources: $resource" "$want" \
    --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
    --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker' \
    --set "agents.harry.jobs[0].worker.resources.$resource"
done
rendered=$(helm template agents "$chart" --values "$values" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker' \
  --set-string 'agents.harry.jobs[0].worker.resources.requests.cpu=1' \
  --set-string 'agents.harry.jobs[0].worker.resources.limits.memory=128Mi' \
  --show-only templates/dispatcher.yaml)
present '\"resources\":{\"limits\":{\"memory\":\"128Mi\"},\"requests\":{\"cpu\":\"1\"}}'

# A persistent job home. Checked inside the CronJob that names it, part by part, because the
# failures are a mount on the wrong container, a second lane silently sharing the claim and
# waiting behind it, or the whole HOME persisting.
cronjob_doc() { awk -v want="  name: $1" 'BEGIN{RS="\n---\n"} {n=split($0, lines, "\n"); for (i=1;i<=n;i++) if (lines[i]==want) {print; exit}}' <<<"$rendered"; }
pod_part() { sed -n "/^          $2:\$/,/^          $3:\$/p" <<<"$1"; }
home=(--set 'agents.harry.persistence.jobHome.size=20Gi'
      --set 'agents.harry.persistence.jobHome.jobs[0]=shift'
      --set 'agents.harry.persistence.jobHome.paths[0]=.claude/projects'
      --set 'agents.harry.persistence.jobHome.paths[1]=.local/share/sageox')
# A schedule on harry's on-request job gives it a CronJob of its own, so this agent has a
# second scheduled lane the home must stay out of.
render "${home[@]}" --set 'agents.harry.jobs[1].trigger.schedules[0]=0 5 * * *'
all=$rendered
shift_doc=$(cronjob_doc agents-harry-shift)
inbox_doc=$(cronjob_doc agents-harry-inbox)
[ -n "$shift_doc" ] && [ -n "$inbox_doc" ] || fail 'expected the shift and inbox CronJobs'
rendered=$(pod_part "$shift_doc" containers volumes)
counted 2 'name: job-home'
present 'mountPath: "/home/agent/.claude/projects"'
present 'subPath: ".claude/projects"'
present 'mountPath: "/home/agent/.local/share/sageox"'
present 'subPath: ".local/share/sageox"'
absent 'mountPath: /home/agent'
counted 1 'name: HOME'
# Claude Code's auto memory lives in .claude/projects and is read as instructions.
counted 1 'name: CLAUDE_CODE_DISABLE_AUTO_MEMORY'
grep -A1 -F 'name: CLAUDE_CODE_DISABLE_AUTO_MEMORY' <<<"$rendered" | grep -qF 'value: "1"' \
  || fail 'expected CLAUDE_CODE_DISABLE_AUTO_MEMORY to be "1"'
rendered=$(pod_part "$shift_doc" initContainers containers)
# The home's own init container, which only creates the directories: its name and its mount.
counted 2 'name: job-home'
counted 1 'mountPath: /job-home'
present 'command: ["mkdir", "-p", "--"]'
absent 'subPath'
rendered=$(sed -n '/^          volumes:$/,$p' <<<"$shift_doc")
counted 1 'claimName: agents-harry-home'
rendered=$inbox_doc
absent 'job-home'
absent 'name: HOME'
absent 'CLAUDE_CODE_DISABLE_AUTO_MEMORY'
# Keeping only ox's data leaves Claude Code's memory as it was.
render "${home[@]}" --set 'agents.harry.persistence.jobHome.paths[0]=.cache/x'
counted 1 'name: HOME'
absent 'CLAUDE_CODE_DISABLE_AUTO_MEMORY'
rendered=$all
counted 1 'claimName: agents-harry-home'
rendered=$(helm template agents "$chart" --values "$values" "${home[@]}" --show-only templates/pvc.yaml)
counted 1 'name: agents-harry-home'
counted 1 'ReadWriteOncePod'
present 'storageClassName: "gp3"'
present 'storage: 20Gi'
counted 3 'helm.sh/resource-policy: keep'
rendered=$(helm template agents "$chart" --values "$values" "${home[@]}" \
  --set 'agents.harry.persistence.jobHome.storageClass=fast' --show-only templates/pvc.yaml)
present 'storageClassName: "fast"'
# Off by default: no claim and no mount anywhere.
render
absent 'job-home'
absent 'name: HOME'
rendered=$(helm template agents "$chart" --values "$values" --show-only templates/pvc.yaml)
absent '-home'
# A slug that no Pod of this chart runs would mount the home nowhere.
for slug in shfit inbox daily-digest; do
  refuses "a job home for $slug" "persistence.jobHome.jobs names $slug" \
    "${home[@]}" --set "agents.harry.persistence.jobHome.jobs[0]=$slug"
done
refuses 'a job home for a worker job' 'persistence.jobHome.jobs names shift' "${home[@]}" \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
refuses 'a job home with no size' "missing property 'size'" \
  --set 'agents.harry.persistence.jobHome.jobs[0]=shift' \
  --set 'agents.harry.persistence.jobHome.paths[0]=.claude/projects'
refuses 'a job home with no paths' "missing property 'paths'" \
  --set 'agents.harry.persistence.jobHome.size=20Gi' \
  --set 'agents.harry.persistence.jobHome.jobs[0]=shift'
# What a later run reads as config or instructions never persists, however it is spelled.
for path in .config .config/sageox .gitconfig .claude .claude/settings.json .claude/hooks/pre .ssh; do
  refuses "a job home path of $path" "persistence.jobHome.paths has $path, which would keep" \
    "${home[@]}" --set "agents.harry.persistence.jobHome.paths[2]=$path"
done
refuses 'a job home path with ..' 'has no . or .. part' \
  "${home[@]}" --set 'agents.harry.persistence.jobHome.paths[2]=.cache/../.config'
refuses 'an absolute job home path' 'jobHome/paths/2' \
  "${home[@]}" --set 'agents.harry.persistence.jobHome.paths[2]=/etc'
refuses 'a job home path inside another' 'list only one of them' \
  "${home[@]}" --set 'agents.harry.persistence.jobHome.paths[2]=.local/share/sageox/ledgers'
# The home's volume name and mounts are the chart's; a shared volume must not reuse either.
shared=(--set 'agents.harry.sharedVolumes[0].claimName=team-share')
refuses 'a shared volume named job-home' 'a volume named job-home' "${home[@]}" "${shared[@]}" \
  --set 'agents.harry.sharedVolumes[0].name=job-home' \
  --set 'agents.harry.sharedVolumes[0].mountPath=/shared'
for mount in /home/agent /home/agent/.claude/projects /home/agent/.local/share/sageox/x; do
  refuses "a shared volume at $mount" "overlaps the job home" "${home[@]}" "${shared[@]}" \
    --set 'agents.harry.sharedVolumes[0].name=shared' \
    --set "agents.harry.sharedVolumes[0].mountPath=$mount"
done
# Agents may share one claim through existingClaim; only the home claims are checked.
helm template agents "$chart" --values "$values" "${home[@]}" \
  --set agents.harry.persistence.existingClaim=agents-ida >/dev/null \
  || fail 'expected a shared existingClaim to render'
refuses 'a job home claim that another agent mounts' \
  "harry: its job home claim agents-harry-home is also a claim ida mounts" "${home[@]}" \
  --set 'agents.ida.persistence.existingClaim=agents-harry-home'
# A shared volume on the job home's claim would let the Deployment hold it, and every run wait.
refuses 'a shared volume on a job home claim' \
  "harry: its job home claim agents-harry-home is also the claim of ida's shared volume shared" \
  "${home[@]}" --set 'agents.ida.sharedVolumes[0].name=shared' \
  --set 'agents.ida.sharedVolumes[0].claimName=agents-harry-home' \
  --set 'agents.ida.sharedVolumes[0].mountPath=/shared'
# Agents foo and foo-home: foo's home claim would be foo-home's own claim.
refuses 'a job home claim that is another agent'"'"'s claim' \
  "harry: its job home claim agents-harry-home is also ida's claim" "${home[@]}" \
  --set 'agents.ida.fullnameOverride=agents-harry-home'

# A job with a work phase: the harness runs in an init container of its own, under its own
# UID, holding nothing the publishing container holds. The defect this guards is a harness
# sharing the credential-holding runner's UID and container, so these assertions are about
# what the `work` container can reach — and the shape that fails them is the one-container
# Pod every other job renders. ida's job secrets are on so there is a second source to keep
# out, and its checkouts so there is a mount that genuinely should cross.
phased=(--set 'agents.ida.jobs[0].work=true'
        --set 'agents.ida.jobSecrets.kubernetesSecret=agent-ida-jobs'
        --set 'agents.ida.jobSecrets.csi.secretProviderClass='
        --set 'agents.ida.persistence.jobCheckouts=true')
render "${phased[@]}"
sweep=$(awk '/^kind: CronJob$/{doc=""} {doc=doc $0 "\n"} /agent-toolkit\/job: "sweep"/{keep=1} /^---$/{if(keep)printf "%s",doc; keep=0; doc=""} END{if(keep)printf "%s",doc}' <<<"$rendered")
[ -n "$sweep" ] || fail 'no CronJob rendered for the phased sweep job'
# The `work` init container, from its name to the next container.
work_container=$(awk '/^            - name: work$/{on=1} on && /^          containers:$/{exit} on' <<<"$sweep")
job_container=$(awk '/^            - name: job$/{on=1} on && /^          volumes:$/{exit} on' <<<"$sweep")
[ -n "$work_container" ] || fail 'a job with work: true renders no work init container'
[ -n "$job_container" ] || fail 'a job with work: true renders no job container'
grep -qF -- '- work' <<<"$work_container" || fail 'the work container does not run `job work`'
grep -qF -- 'runAsUser: 10002' <<<"$work_container" || fail 'the work container does not run as UID 10002'
grep -qF -- 'runAsUser: 10001' <<<"$job_container" || fail 'the job container does not run as UID 10001'
grep -qF -- 'runAsUser: 10001' <<<"$work_container" && fail 'the work container shares the publishing UID'
for reach in secrets-store job-secrets-store --secrets --job-secrets 'name: agent-data' 'name: secrets' 'name: job-secrets'; do
  grep -qF -- "$reach" <<<"$work_container" && fail "the work container can reach $reach"
done
grep -qF -- '- --stage' <<<"$job_container" || fail 'the job container is not told where the stage is'
grep -qF -- '/mnt/job-secrets-store' <<<"$job_container" || fail 'the job container lost its job secrets'
awk '/name: job-stage/{getline; getline; print}' <<<"$job_container" | grep -qF 'readOnly: true' \
  || fail 'the job container can write the stage the work phase hands it'
awk '/name: checkouts/{getline; getline; getline; print}' <<<"$work_container" | grep -qF 'readOnly: true' \
  || fail 'the work container can write the checkouts'
# Its own copy of the bundle, staged under its own UID: the job container's is the one whose
# commands run with credentials.
grep -qF -- '- name: stage-work' <<<"$sweep" || fail 'the work phase has no bundle of its own'
grep -qF -- 'install -d -m 0700 /work/ida' <<<"$sweep" || fail 'the work bundle is not staged into job-work'
grep -cF -- '- name: job-stage' <<<"$sweep" | grep -qx 3 || fail 'job-stage is not exactly one volume and two mounts'
# And nothing of it on a job that did not ask.
render
absent '- name: work'
absent 'job-stage'
absent 'runAsUser: 10002'

refuses 'a work phase on a worker' 'job shift has work: true, which only a scheduled local command job can have' \
  --set 'agents.harry.jobs[0].work=true' \
  --set agents.harry.dispatcher.tokenSecret=dispatcher-auth \
  --set 'agents.harry.jobs[0].worker.serviceAccountName=task-worker'
refuses 'a work phase on a mirrored prompt job' "at '/agents/harry/jobs/2/work': false schema" \
  --set 'agents.harry.jobs[2].work=true'
grep -qF -- '/work/.gitconfig' <<<"$sweep" || fail 'the work phase has no HOME telling Git the read-only checkouts are safe'
refuses 'a shared volume mounted over the stage' \
  'ida: sharedVolumes[shared] mounts at /stage, which overlaps /stage, where job sweep'"'"'s publish container reads the work phase'"'"'s output; move it' \
  "${phased[@]}" \
  --set 'agents.ida.sharedVolumes[0].name=shared' \
  --set 'agents.ida.sharedVolumes[0].mountPath=/stage' \
  --set 'agents.ida.sharedVolumes[0].claimName=shared'
refuses 'a shared volume named like the work stage' \
  "ida: sharedVolumes has a volume named job-stage, a name the chart gives job sweep's work phase; rename it" \
  "${phased[@]}" \
  --set 'agents.ida.sharedVolumes[0].name=job-stage' \
  --set 'agents.ida.sharedVolumes[0].mountPath=/shared' \
  --set 'agents.ida.sharedVolumes[0].claimName=shared'
refuses 'a work phase beside a cluster token' \
  'job sweep has work: true and serviceAccount.automountJobToken is set' \
  --set 'agents.ida.jobs[0].work=true' --set agents.ida.serviceAccount.automountJobToken=true

printf 'jobs.sh: ok\n'
