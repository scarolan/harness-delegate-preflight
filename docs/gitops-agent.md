# GitOps agent preflight

One bash script that checks whether a Kubernetes cluster and its network can run the
Harness GitOps agent, with the Argo CD that Harness installs, and says what to fix when
they can't. Hand it to whoever owns the cluster, have them run it before the install, and
read the report.

It runs on Linux and macOS (bash 3.2 or later) and needs only `curl`. The cluster checks
also need `kubectl`. It uses `helm` to list the images and `git` to test a repository, if
they're there. It installs nothing and changes nothing, apart from a short-lived probe pod,
which it deletes.

```bash
curl -fsSLO https://raw.githubusercontent.com/scarolan/harness-delegate-preflight/v1.1.0/harness-gitops-agent-preflight.sh
bash harness-gitops-agent-preflight.sh -n harness-gitops --git-url https://bitbucket.org/<workspace>/<repo>.git
```

To check the download first, compare its SHA-256:

```bash
echo "d872eae32d2a54586c4d25d8e54e39deed6e586b9327325163652de58a56fe45  harness-gitops-agent-preflight.sh" | shasum -a 256 -c   # or sha256sum -c
```

The script and its checksum are also on the [v1.1.0 release](https://github.com/scarolan/harness-delegate-preflight/releases/tag/v1.1.0).

Create the namespace first. The Harness install doesn't. For the delegate, see the
[main README](../README.md).

It works with any Git host that speaks HTTPS, such as GitHub, GitLab or Bitbucket Server.
Bitbucket Cloud is the default. With `--git-url`, it tests the host in that URL instead.
Use `--git-host` to test other hosts too.

## What it checks

| Section | Checks |
|---|---|
| This machine | OS, architecture, the tools it found |
| Proxy | Which proxy applies (`--proxy` or `HTTPS_PROXY`). A proxy on localhost (an SSM or SSH tunnel) is this machine only. The script doesn't give it to the probe pod or put it in the install command. kubectl keeps the shell's proxy, or uses `--kube-proxy` |
| Harness account | With `-a`, finds the cluster your account is on and warns if the URL you gave is a different one |
| Harness endpoints | DNS, HTTPS, TLS (and whether something is inspecting it), clock skew, and the address the agent polls, `<Harness URL>/gitops`. Without a token that address answers HTTP 401, which is the expected answer. A web-filter block page has a different title and fails |
| Images | Renders the GitOps chart with `helm template`, then tests every image: registry auth, the manifest for the nodes' architecture, and a real layer download. Without `helm` it uses the list for chart 1.3.0 |
| Git server | HTTPS to the Git host (`bitbucket.org` and `api.bitbucket.org` by default), SSH on port 22 with `--git-ssh`, and with `--git-url` a real read of the repository: auth OK, auth failed, or repository not found |
| Kubernetes version | The cluster against the Kubernetes versions the bundled Argo CD is tested on. The script knows Argo CD 3.3 (Kubernetes 1.32 to 1.35) and 3.5 (1.33 to 1.36). For other versions it says to check the Argo CD docs |
| Namespace | It must exist, because the Harness install doesn't create it. Also Pod Security labels, quotas, LimitRanges and NetworkPolicies in it |
| Permissions | `kubectl auth can-i` for what the chart creates. A failure names the missing resources and verbs. `--namespaced` skips the cluster-wide ones (ClusterRole, ClusterRoleBinding, CRD) |
| Existing Argo CD | Argo CD CRDs and pods already on the cluster. This warns and doesn't fail. If the CRDs exist, the summary adds `--set argo-cd.crds.install=false` to the install command |
| Capacity | About 2 vCPU and 4 GB for the agent plus Argo CD (4 vCPU and 8 GB with `--ha`), and 20 GB of node disk. These are estimates |
| From inside the cluster | Starts a pod from the agent image and reruns the network checks from it, so you test the cluster's egress, not your laptop's. The Git repository read stays on your machine, so the token never goes into the cluster. An image pull that fails is classified: tag missing, auth, or network. A pod the cluster refuses to create is too: Pod Security, Gatekeeper, Kyverno, Binary Authorization, a quota or LimitRange, RBAC |
| `--check host[:port]` | Anything else the agent needs: other Git servers, artifact repos, cloud APIs |

When something fails it says why in plain words (a firewall dropping packets, a NetworkPolicy
blocking egress, a proxy asking for credentials, TLS inspection with an untrusted CA, ...)
and what to change. The summary ends with the `helm install` settings for this cluster.

Do not delete Argo CD CRDs to make room for the agent. Deleting a CRD deletes every Argo CD
Application and project of that kind.

## Examples

```bash
# The defaults: namespace harness-gitops, Bitbucket Cloud, a read of one repository
bash harness-gitops-agent-preflight.sh --git-url https://bitbucket.org/<workspace>/<repo>.git

# Test the service account's API token. read -rs keeps it out of your shell history.
# For a Bitbucket Cloud API token, --git-user is the account's Bitbucket user name, not its email
read -rs BB_TOKEN && export BB_TOKEN
bash harness-gitops-agent-preflight.sh --git-url https://bitbucket.org/<workspace>/<repo>.git \
  --git-user <Bitbucket user name> --git-token-env BB_TOKEN

# GitHub instead of Bitbucket: the hosts to test come from the URL
bash harness-gitops-agent-preflight.sh --git-url https://github.com/<owner>/<repo>.git

# The Namespaced option in the Harness wizard, a user who is admin in one namespace
bash harness-gitops-agent-preflight.sh -n harness-gitops --namespaced

# High availability, and SSH to the Git server too
bash harness-gitops-agent-preflight.sh --ha --git-ssh

# Behind a proxy
bash harness-gitops-agent-preflight.sh --proxy http://user:pass@proxy.corp:3128

# The API server is reached through a tunnel on this machine, and pods use a different proxy
bash harness-gitops-agent-preflight.sh --kube-proxy http://localhost:8888 \
  --pod-proxy http://proxy.corp:3128

# On EKS the context is an ARN. The cluster name is enough
bash harness-gitops-agent-preflight.sh --context vz-dev

# Every node has a taint. The probe pod needs the same tolerations as the agent
bash harness-gitops-agent-preflight.sh --toleration CriticalAddonsOnly:NoSchedule \
  --node-selector role=platform

# The images are mirrored into your own registry
bash harness-gitops-agent-preflight.sh --image registry.corp.com/harness/gitops-agent:v0.128.0 \
  --image registry.corp.com/harness/argocd:v3.5.3 --image-pull-secret regcred
```

`--help` lists every option. The ones you will use most:

| Option | Use |
|---|---|
| `-n NS` | The namespace for the agent. Default `harness-gitops`. It must exist |
| `-a ID` | Your Harness account ID, to confirm it is on the Harness cluster you use |
| `--namespaced` | You chose "Namespaced" in the wizard |
| `--ha` | You chose "High Availability" |
| `--git-url URL` | A repository the agent will read. Repeat for more |
| `--git-user NAME` | The user name for the token. For a Bitbucket Cloud API token, the account's Bitbucket user name. The default, `x-bitbucket-api-token-auth`, works only for repository or workspace access tokens |
| `--git-token-env VAR` | The name of an environment variable that holds the Git token |
| `--git-ssh` | Also test SSH (port 22) to the Git host |
| `--no-in-cluster` | Skip the probe pod |
| `--probe-image IMAGE` | Run the probe pod from this image. It needs `bash` and `curl` |
| `--context NAME` | The kube context. On EKS, the cluster name matches the end of the ARN |
| `--toleration KEY[=VALUE]:EFFECT` | A toleration for the probe pod. Repeat for more. Without `=VALUE` the operator is Exists. If the probe pod can't be scheduled because of a taint, the script lists the flags to add |
| `--node-selector K=V` | A node label the probe pod must match. Repeat for more |
| `--pod-proxy URL` | The proxy the probe pod uses, or `none`. By default, the proxy this machine uses (`--proxy` or `HTTPS_PROXY`), unless it is on localhost |
| `--kube-proxy URL` | The proxy kubectl uses to reach the API server. By default kubectl keeps the shell's `HTTPS_PROXY` |

## The install command

The summary ends with the settings this cluster needs:

```
helm repo add harness-gitops https://harness.github.io/gitops-helm
helm install <agent-name> harness-gitops/gitops-helm --namespace <ns> -f <values.yaml from the Harness wizard> \
  --set argo-cd.crds.install=false      # only if Argo CD CRDs exist
  --set agent.proxy.enabled=true ...    # only if a proxy is needed
  --set agent.existingSecrets.caBundle=harness-agent-ca   # only if TLS is inspected
  --set-string 'global.tolerations[0].key=...'            # only with --toleration
  --set-string 'global.nodeSelector.role=platform'        # only with --node-selector
```

`global.tolerations` and `global.nodeSelector` reach the agent and every Argo CD pod in
chart 1.3.0. The upgrader CronJob doesn't take them. A proxy on localhost never goes into the
install command, because pods can't reach this machine.

Get `values.yaml` from the Harness wizard (the Helm Chart tab). The script never asks for
it and never reads it.

## The report

Every run saves a plain-text copy to `./harness-gitops-agent-preflight-<time>.txt`. Use
`--report FILE` to choose the name and `--no-report` for none. Proxy passwords and Git tokens
are masked on screen and in the report, including a token written into a `--git-url`
(`https://user:TOKEN@host/...`), though `--git-token-env` is the better way to pass one. Nothing is sent anywhere. Send the report to Harness
Support if you need help.

## Exit status

| | |
|---|---|
| 0 | Nothing failed (warnings are fine) |
| 1 | At least one check failed |
| 2 | Bad usage |

## Tests

`tests/gitops-k8s-scenarios.sh` runs the script against a cluster, in a scratch namespace
(`hgpf-test`) that it deletes at the end. It needs a cluster that enforces NetworkPolicies
(EKS with the VPC CNI policy engine, k3s, Rancher Desktop and Calico do). Run it as a cluster
admin. For one scenario it creates three empty Argo CD CRDs and deletes them after. It skips
that scenario if the cluster already has the CRDs.

| Scenario | Simulates |
|---|---|
| `baseline` | A ready namespace: exit 0 |
| `no_namespace` | The namespace is missing: fails and says to create it |
| `existing_crds` | Argo CD CRDs already installed: warns and prints `--set argo-cd.crds.install=false` |
| `netpol` | Egress denied: the probe pod fails, not this machine |
| `rbac` | A user who can't create what the chart installs: fails and names the verbs |
| `bad_git_token` | A token the Git host refuses: "auth failed" |
| `namespaced` | `--namespaced` as a user who is admin in one namespace only: exit 0, cluster-wide checks skipped |
| `tunnel` | The API server is reachable only through a proxy on localhost, with an EKS-style ARN context. Checks the shell's proxy, `--kube-proxy`, no proxy, and a cluster name that matches two contexts. Needs `python3` |
| `pod_proxy` | `--pod-proxy` with a proxy pods can't reach (the password stays hidden), and `--pod-proxy none` |
| `taint` | Every node tainted for a minute or two (NoSchedule, so nothing running moves). Without `--toleration` it fails and lists the flag. With it, exit 0 and the install command gets `global.tolerations`. A `--node-selector` no node matches fails |

```bash
CONTEXT=<kube context> tests/gitops-k8s-scenarios.sh            # all of them
CONTEXT=<kube context> tests/gitops-k8s-scenarios.sh netpol     # some
GIT_URL=<a public repo> CONTEXT=<kube context> tests/gitops-k8s-scenarios.sh baseline
```

`tests/gitops-redact.sh` needs no cluster or network. It checks that tokens in URLs are
hidden before anything reaches the screen or the report.
