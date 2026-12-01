# GitOps agent preflight

`harness-gitops-agent-preflight.sh` checks that a cluster and its network can run the
Harness GitOps agent with the Argo CD that Harness installs. Run it before the install, from
a machine that has `kubectl` access to the cluster.

It needs `curl`. It uses `kubectl` for the cluster checks, `helm` to list the images, and
`git` to test a repository. It installs nothing. It starts one short-lived probe pod and
deletes it. It sends nothing anywhere. It masks proxy passwords and tokens in the screen and
in the report.

Exit status: 0 if nothing failed, 1 if a check failed, 2 for bad usage. Warnings don't fail.

```bash
bash harness-gitops-agent-preflight.sh -n harness-gitops \
  --git-url https://bitbucket.org/<workspace>/<repo>.git
```

## Options you will use

| Option | Use |
|---|---|
| `-n NS` | The namespace for the agent. It must exist |
| `--namespaced` | You chose "Namespaced" in the wizard. Skips cluster-wide checks |
| `--ha` | You chose "High Availability". Raises the capacity estimate |
| `--git-url URL` | A repository the agent will read. Repeat for more |
| `--git-token-env VAR` | The name of an environment variable that holds the Git token |
| `--git-ssh` | Also test SSH (port 22) to the Git host |
| `--proxy URL` | The proxy to test. Default: `HTTPS_PROXY` |
| `--no-in-cluster` | Skip the probe pod |
| `--image IMAGE` | Test this image instead of the chart's list (for mirrors) |
| `--report FILE`, `--no-report` | Where the report goes. Default: `./harness-gitops-agent-preflight-<time>.txt` |

Run `--help` for the rest.

## What each check does

1. **This machine.** OS, architecture and the tools found.
2. **Harness account.** With `--account-id`, it asks Harness which cluster the account is on
   and fails if you gave the wrong URL.
3. **Harness endpoints.** DNS, HTTPS, the TLS certificate (and whether something re-signs
   it), and the clock. It also tests the address the agent polls, `<harness url>/gitops`.
   Without a token it answers HTTP 401, which is the expected answer. The script also
   accepts 200, 403, 404 and 405 if the page title says Harness. A web-filter block page has a
   different title and fails.
4. **Images.** It renders the GitOps chart with `helm template` and tests every image in
   it: registry login, the manifest for the node architecture, and a real layer download.
   Without `helm`, it uses the list for chart 1.3.0.
5. **Git.** HTTPS to the Git host (default `bitbucket.org` and `api.bitbucket.org`), and
   SSH with `--git-ssh`. With `--git-url` it runs `git ls-remote` and reports one of:
   auth OK, auth failed, or repository not found. The token comes from the environment
   variable you name. It never appears in a command line or in the output.
6. **Kubernetes version.** It compares the cluster with the Kubernetes versions the bundled
   Argo CD is tested on. The script knows Argo CD 3.3 (Kubernetes 1.32 to 1.35) and 3.5
   (1.33 to 1.36). For other versions it tells you to check the Argo CD docs.
7. **Namespace.** It must exist. The Harness install doesn't create it. The script also
   reports Pod Security labels, quotas, LimitRanges and NetworkPolicies in it.
8. **Permissions.** `kubectl auth can-i` for create, get, list, patch and delete on
   Deployments, Services, StatefulSets, NetworkPolicies, ServiceAccounts, Roles,
   RoleBindings, ConfigMaps and Secrets, and (without `--namespaced`) ClusterRoles,
   ClusterRoleBindings and CRDs. A failure names the missing resources and verbs.
9. **Existing Argo CD.** It looks for the `applications`, `applicationsets` and
   `appprojects` CRDs, and for Argo CD pods in any namespace. This is a warning, not a
   failure. If the CRDs exist, the summary adds `--set argo-cd.crds.install=false` to the
   install command. Do not delete the CRDs to make room. Deleting a CRD deletes every
   object of that kind.
10. **Capacity.** About 2 vCPU and 4 GB for the agent plus Argo CD (4 vCPU and 8 GB with
    `--ha`), and 20 GB of node disk. These are estimates.
11. **From inside the cluster.** It starts a pod from the agent image and runs checks 3 to
    5 from there, except the repository read in check 5. That stays on this machine so the
    Git token never goes into the cluster. A laptop and a pod often have different network paths (NAT, NetworkPolicies,
    node proxies). A failed image pull is sorted into: tag missing, login, or network. A pod
    the cluster refuses is sorted into: Pod Security, Gatekeeper, Kyverno, Binary
    Authorization, quota, LimitRange or RBAC. The probe pod needs `bash` and `curl` in the
    image. If the image lacks them, use `--probe-image`.

## The summary

The summary lists what failed, what to look at, and an install command with the settings
this network needs:

```
helm repo add harness-gitops https://harness.github.io/gitops-helm
helm install <agent-name> harness-gitops/gitops-helm --namespace <ns> -f <values.yaml from the wizard> \
  --set argo-cd.crds.install=false      # only if Argo CD CRDs exist
  --set agent.proxy.enabled=true ...    # only if a proxy is needed
  --set agent.existingSecrets.caBundle=harness-agent-ca   # only if TLS is inspected
```

Get `values.yaml` from the Harness wizard (Helm Chart tab). The script never asks for it
and never reads it.

## Tests

`tests/gitops-k8s-scenarios.sh` runs the script against a cluster. See the README.
