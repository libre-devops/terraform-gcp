<div align="center">
  <a href="https://libredevops.org">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://libredevops.org/assets/libre-devops-white.png">
      <img alt="Libre DevOps" src="https://libredevops.org/assets/libre-devops-black.png" width="300">
    </picture>
  </a>
</div>

# Terraform for Google Cloud

A single GitHub Action to plan, apply, and destroy Terraform on Google Cloud, signed in with GitHub OIDC and gated by tflint and trivy.

[![CI](https://github.com/libre-devops/terraform-gcp/actions/workflows/ci.yml/badge.svg)](https://github.com/libre-devops/terraform-gcp/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/libre-devops/terraform-gcp?sort=semver&label=release)](https://github.com/libre-devops/terraform-gcp/releases/latest)
[![Last commit](https://img.shields.io/github/last-commit/libre-devops/terraform-gcp)](https://github.com/libre-devops/terraform-gcp/commits)
[![License](https://img.shields.io/github/license/libre-devops/terraform-gcp)](./LICENSE)

---

## Overview

`terraform-gcp` is one composite GitHub Action that runs the Terraform lifecycle against Google
Cloud: init, validate, lint, scan, plan, apply, and destroy, driven by `run-*` toggles. It signs in by
impersonating a service account through Workload Identity Federation with the job's GitHub OIDC
token, so no service account key is stored anywhere, and it gates configuration with
[tflint](https://github.com/terraform-linters/tflint) and
[trivy](https://github.com/aquasecurity/trivy). It builds on the
[LibreDevOpsHelpers](https://www.powershellgallery.com/packages/LibreDevOpsHelpers) PowerShell
module, follows the [Libre DevOps Terraform standard](https://libredevops.org/docs/documents/terraform-standards),
and is the Google Cloud twin of [`terraform-azure`](https://github.com/libre-devops/terraform-azure).

## Azure equivalent

| Azure | Google Cloud | Notes |
|-------|--------------|-------|
| Microsoft Entra Workload ID | IAM Workload Identity Federation | Both swap the job's GitHub OIDC token for short-lived credentials. Azure holds the trust in a federated credential on an application or managed identity, Google Cloud in a workload identity pool provider. |
| Microsoft Entra ID (an application or a managed identity) | IAM (a service account) | The identity Terraform runs as. On Azure the token signs in as it directly. On Google Cloud the federated identity impersonates it, which takes the Workload Identity User role on the service account. |
| Azure Blob Storage (the `azurerm` backend) | Cloud Storage (the `gcs` backend) | Azure locks the state with a blob lease. Cloud Storage holds a lock object beside the state, and its backend takes a prefix where `azurerm` takes a key. |
| Azure subscription | Google Cloud project | What a run deploys into, named by `gcp-project-id`. Google Cloud has no resource groups: the project is the boundary around the resources. |

Libre DevOps Azure repository: [terraform-azure](https://github.com/libre-devops/terraform-azure).

## Usage

```yaml
jobs:
  terraform:
    runs-on: ubuntu-latest
    permissions:
      id-token: write   # required for GitHub OIDC
      contents: read
    steps:
      - uses: actions/checkout@v4

      - name: Terraform plan
        uses: libre-devops/terraform-gcp@v1
        with:
          terraform-code-location: examples
          terraform-stack-to-run-json: '["complete"]'
          run-terraform-plan: true
          gcp-workload-identity-provider: ${{ secrets.GCP_WORKLOAD_IDENTITY_PROVIDER }}
          gcp-service-account: ${{ secrets.GCP_SERVICE_ACCOUNT }}
          gcp-project-id: ${{ secrets.GCP_PROJECT_ID }}
          gcp-region: ${{ vars.GCP_REGION }}
          backend-bucket: ${{ secrets.GCP_TFSTATE_BUCKET }}
```

Add `run-terraform-apply: true` to apply the saved plan. A destroy is a run of its own:
`run-terraform-plan: false`, `run-terraform-plan-destroy: true` and `run-terraform-destroy: true`.
The lint and scan gates are skipped on a destroy run. In your own workflows, pin the action by
commit SHA rather than by `v1`.

The values come from the
[organisation bootstrap](https://github.com/libre-devops/terraform-gcp-org-bootstrap), which
publishes the region as an organisation variable and the rest as organisation secrets. None is a
password, since there are no keys, but as secrets the project and the service account are masked in
the logs. The action masks the project number as well, which it reads from the provider's name
(`mask-gcp-project-number`): Terraform prints the number on its own wherever a resource has a
`project_number`, and a secret that holds the whole name does not cover that.

### Sign-in

The action impersonates `gcp-service-account` with
[`google-github-actions/auth`](https://github.com/google-github-actions/auth) and the job's OIDC
token, and has no inputs for service account keys. A project needs a workload identity pool with an
OIDC provider for `https://token.actions.githubusercontent.com`, whose attribute condition allows
the repository's owner, and the service account has to let the repository impersonate it:

```hcl
resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = "<pool>"
  workload_identity_pool_provider_id = "<provider>"
  attribute_condition                = "assertion.repository_owner == '<owner>'"

  attribute_mapping = {
    "google.subject"             = "assertion.sub"
    "attribute.repository"       = "assertion.repository"
    "attribute.repository_owner" = "assertion.repository_owner"
  }

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account_iam_member" "github" {
  service_account_id = "projects/<project-id>/serviceAccounts/<service-account-email>"
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/projects/<project-number>/locations/global/workloadIdentityPools/<pool>/attribute.repository/<owner>/<repository>"
}
```

`gcp-workload-identity-provider` is the provider's full resource name, with the project number:
`projects/<project-number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`.

The sign-in writes a credential configuration file, `gha-creds-*.json`, into the workspace and
removes it when the job ends. It holds no service account key. Check the repository out before the
action runs, since a checkout after it deletes the file, and keep the file out of anything the job
commits or uploads.

With `use-gcp-oidc-login: false` the action signs in to nothing, and Terraform uses the credentials
the environment already has: the service account attached to a self-hosted runner, or an earlier
step.

### State

A stack declares the `gcs` backend with nothing in it. Cloud Storage keeps the lock itself, as an
object beside the state, so there is no lock setting:

```hcl
terraform {
  backend "gcs" {}
}
```

The action passes the rest to `terraform init`: `backend-bucket` as the bucket, and a state prefix
for each stack, `<repository>-<stack>`. The `gcs` backend has a prefix where other backends have a
key. `terraform-workspace` (default `dev`) separates environments within that prefix: Cloud Storage
holds a workspace's state at `<prefix>/<workspace>.tfstate`.

Init runs with `-reconfigure` and no `-upgrade`, so a stack's `.terraform.lock.hcl` decides the
provider versions. Add `-upgrade` through `terraform-init-extra-args-json` to take the newest the
constraints allow.

### Conftest

`run-conftest` is off by default: the Libre DevOps Rego library holds Azure naming rules today. To
check plans against your own Rego policies, set `run-conftest: true` with `conftest-policies-path`
(a folder in the checkout) or `conftest-policies-repo` (a repository with a `policies` folder).

### Terraform policy

`libre-devops/terraform-gcp/policy` checks [Terraform policies](https://developer.hashicorp.com/terraform/policy)
(`.policy.hcl`) and their tests (`.policytest.hcl`) with `tfpolicy`: the format, the
[Libre DevOps standard](https://libredevops.org/docs/documents/terraform-policy-standards), the attributes
they read against the provider schemas, and the tests, which have to prove something. It signs in to
nothing, so it can run on every pull request. It needs `terraform` on the path.

```yaml
      - name: Check the Terraform policies
        uses: libre-devops/terraform-gcp/policy@v1
        with:
          policies-path: policies
          tests-path: tests   # empty when the tests are beside the policies
```

The main action does the same with `run-tfpolicy: true`, after it signs in and before it plans. Neither
judges a real plan: that takes HCP Terraform or Terraform Enterprise, with the folder attached as a policy set.
Without one, `terraform plan -policies=...` reports an error, judges nothing and still exits 0.

## Inputs

Every input is optional. Booleans are the strings `true` and `false`.

### What to run

| Input | Default | Description |
|-------|---------|-------------|
| `terraform-code-location` | `examples` | Path to the Terraform code root that holds the stack subfolders. |
| `terraform-stack-to-run-json` | `["complete"]` | JSON array of stacks to run by subfolder name, or ["all"] for every numbered stack (for example 01-network) in numeric order. |
| `terraform-workspace` | `dev` | Terraform workspace to select or create, the built-in way to separate environments within a stack's state. Set it to the environment (for example dev, prd). Empty to stay on the default workspace. |
| `run-terraform-init` | `true` | Run terraform init. |
| `run-terraform-validate` | `true` | Run terraform validate. |
| `run-terraform-plan` | `true` | Run terraform plan. |
| `run-terraform-plan-destroy` | `false` | Run terraform plan -destroy. |
| `run-terraform-apply` | `false` | Run terraform apply of the saved plan. |
| `run-terraform-destroy` | `false` | Run terraform destroy of the saved destroy plan. |

### Extra arguments

| Input | Default | Description |
|-------|---------|-------------|
| `terraform-init-extra-args-json` | `["-reconfigure"]` | Extra args for init (JSON array). There is no -upgrade by default, so a stack's dependency lock file decides the provider versions. |
| `terraform-plan-extra-args-json` | `[]` | Extra args for plan (JSON array). |
| `terraform-plan-destroy-extra-args-json` | `[]` | Extra args for plan -destroy (JSON array). |
| `terraform-apply-extra-args-json` | `[]` | Extra args for apply (JSON array). |
| `terraform-destroy-extra-args-json` | `[]` | Extra args for destroy (JSON array). |

### State and plan files

| Input | Default | Description |
|-------|---------|-------------|
| `backend-bucket` |  | Cloud Storage bucket that holds the Terraform state. When set, init gets -backend-config=bucket=<value>, unless the init args already set the bucket. |
| `terraform-init-create-backend-state-file-name` | `true` | Create a per-stack backend state prefix on init (<repository>-<stack>), unless the init args already set the prefix. The gcs backend has a prefix where other backends have a key: the state is the object <prefix>/<workspace>.tfstate. |
| `terraform-init-create-backend-state-file-prefix` |  | Start of the backend state prefix, in place of the repository name. |
| `terraform-init-create-backend-state-file-suffix` |  | End of the backend state prefix, after the stack name. |
| `terraform-plan-file-name` | `tfplan.plan` | Plan file name. |
| `terraform-destroy-plan-file-name` | `tfplan-destroy.plan` | Destroy plan file name. |
| `create-terraform-workspace` | `true` | Create or select the Terraform workspace. |

### Terraform install

| Input | Default | Description |
|-------|---------|-------------|
| `install-tenv-terraform` | `true` | Install Terraform via tenv. |
| `terraform-version` | `latest` | Terraform version: a full version such as "1.17.3", a prefix such as "1.17" for its newest patch, "latest" or "latest-1". |

### Linting, scanning and policy

| Input | Default | Description |
|-------|---------|-------------|
| `run-tflint` | `true` | Run tflint against each stack. |
| `install-tflint` | `true` | Install tflint. |
| `tflint-config-file` |  | Path to a .tflint.hcl config file. Empty to use the stack default. |
| `tflint-softfail` | `false` | Soft-fail tflint findings (log instead of failing). |
| `tflint-extra-args-json` | `[]` | Extra args for tflint (JSON array). |
| `run-trivy` | `true` | Run a trivy config scan against each stack. |
| `install-trivy` | `true` | Install trivy. |
| `trivy-skip-checks` |  | Comma-separated trivy check ids to skip. |
| `trivy-softfail` | `false` | Soft-fail trivy findings (log instead of failing). |
| `trivy-extra-args-json` | `[]` | Extra args for trivy (JSON array). |
| `run-conftest` | `false` | Run Conftest/OPA policies against the plan JSON after planning. Off by default: the Libre DevOps Rego library holds Azure naming rules today, so point conftest-policies-path or conftest-policies-repo at your own policies. |
| `install-conftest` | `true` | Install conftest. |
| `conftest-policies-path` |  | Local path to a Rego policy directory. Overrides conftest-policies-repo when set. |
| `conftest-policies-repo` |  | Policies repository to clone when conftest-policies-path is empty (owner/repo or a git URL), with the policies in its policies folder. Empty by default. |
| `conftest-policies-ref` | `main` | Branch or tag of the policies repository to clone. |
| `conftest-fail-on-warn` | `false` | Fail the run on Conftest warn findings. Off by default so they are informational. |
| `run-tfpolicy` | `false` | Check the repository's own Terraform policies (.policy.hcl) and their tests with tfpolicy, before the plan. Does not judge the plan: HCP Terraform does that. Skipped on destroy runs. |
| `install-tfpolicy` | `true` | Install tfpolicy. |
| `tfpolicy-version` | `0.5.0` | tfpolicy version to install. A fixed one by default, because the policy language still changes between releases; 'latest' is accepted. |
| `tfpolicy-policies-path` | `policies` | Folder of Terraform policies (.policy.hcl). |
| `tfpolicy-tests-path` | `tests` | Folder of their tests (.policytest.hcl). Empty when they are beside the policies. |
| `tfpolicy-exclude-rules-json` | `[]` | Rules of the Libre DevOps Terraform policy standard to leave out (JSON array). |
| `tfpolicy-softfail` | `false` | Soft-fail Terraform policy checks (log instead of failing). |

### Google Cloud sign-in

| Input | Default | Description |
|-------|---------|-------------|
| `use-gcp-oidc-login` | `true` | Impersonate gcp-service-account through gcp-workload-identity-provider with the job's GitHub OIDC token (the job needs permissions: id-token: write). Set false to sign in to nothing: Terraform then uses whatever credentials the environment already has, such as the service account attached to a self-hosted runner or an earlier step. The action takes no service account keys. |
| `gcp-workload-identity-provider` |  | Full resource name of the workload identity pool provider that trusts GitHub: projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>. Required when use-gcp-oidc-login is true. Its attribute condition has to allow this repository. |
| `gcp-service-account` |  | Email of the service account to impersonate. Required when use-gcp-oidc-login is true. It has to grant this repository the Workload Identity User role (roles/iam.workloadIdentityUser) through the provider's pool. |
| `gcp-project-id` |  | Google Cloud project id. When set it is exported as GOOGLE_PROJECT and GOOGLE_CLOUD_PROJECT for Terraform, whether or not the action signs in. The sign-in does not need it: when empty, the sign-in gives Terraform the project the service account is in. |
| `gcp-region` |  | Google Cloud region. When set it is exported as GOOGLE_REGION for Terraform, whether or not the action signs in. The sign-in does not need it. |
| `mask-gcp-project-number` | `true` | Mask the Google Cloud project number in the logs. It is read from gcp-workload-identity-provider, and Terraform prints it wherever a resource has a project_number, such as a bucket in a destroy plan. |

### Behaviour

| Input | Default | Description |
|-------|---------|-------------|
| `delete-plan-files` | `true` | Delete plan files after the run. |
| `enable-pretty-print-of-findings` | `true` | Print a neat end-of-run summary of the tflint, trivy, conftest, and tfpolicy findings (re-shown out of the verbose logs) when the run has no hard errors. |
| `export-git-context` | `true` | Export the checkout's git branch and repo URL as TF_VAR_deployed_branch / TF_VAR_deployed_repo, so a stack root variable forwarded into the labels module produces deployed_branch / deployed_repo labels. |
| `debug-mode` | `false` | Enable debug logging (TF_LOG=DEBUG and DEBUG log level). |
| `log-level` | `INFO` | Minimum log level: TRACE, DEBUG, INFO, WARN, ERROR, FATAL. |
| `log-format` | `Text` | Log output format: Json, JsonIndented, or Text. Defaults to Text for readability; set Json for compact OTEL-style records (better for export/ingestion). |

## Requirements

- A service account the repository can impersonate through GitHub OIDC, with the roles its Terraform
  needs, and `permissions: id-token: write` on the job.
- A Cloud Storage bucket for the state, which the service account can read and write.
- Terraform (installed by the action via tenv) and, when scanning, tflint and trivy (installed by
  the action).
- `tfpolicy`, when checking Terraform policies, is installed by the action. It is free to use under
  HashiCorp's own licence agreement, not an open source one.

## Developing and releasing

Local development and releases use **PowerShell 7+** and **[`just`](https://github.com/casey/just)**
(`brew install just`, or `uv tool add rust-just` then `uv run just <recipe>`), since the recipes
wrap the same [LibreDevOpsHelpers](https://www.powershellgallery.com/packages/LibreDevOpsHelpers)
module the action runs. `just update-ldo-pwsh` installs or force-updates that module from PSGallery;
`just validate` and `just test` run the checks (with `just scan` for Trivy only and `just pwsh-analyze`
for PSScriptAnalyzer only); to release, bump and publish with
`just increment-release [patch|minor|major]`, then move the major alias with `just force-push-tag v1`.

To run the engine by hand on an example, sign in with `gcloud auth application-default login`, set
`GCP_TFSTATE_BUCKET` and `GCP_PROJECT_ID` in the environment, then `just plan`, `just apply` or
`just destroy`.

## Contributing

Issues and pull requests are welcome. Please read the
[Libre DevOps standards](https://libredevops.org/docs/documents) and keep changes consistent with
them. Run the repository checks before opening a pull request.

## License

Released under the [MIT License](./LICENSE).

---

<div align="center">
<sub>
Part of <a href="https://libredevops.org">Libre DevOps</a>: free, open, and opinionated DevOps
tooling and standards. This project is provided as-is, without warranty; review and test it
against your own requirements before use in production.
</sub>
</div>
