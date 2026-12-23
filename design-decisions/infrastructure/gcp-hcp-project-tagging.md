# Apply Required GCP Tags Through Folder Inheritance

***Scope***: GCP-HCP

**Date**: 2026-12-15

**Status**: Proposed

## Decision

Define the required **CMDB Application Code** and **Cost Center** Tags under the `gcp.redhat.com` organization and manage GCP HCP folder bindings in Terraform. Bind application code `OSD-005` and default cost center `732` to the `GCP HCP` folder, overriding cost center to `145` on `GCP HCP Production`, so existing and future descendant projects receive the required effective Tags without per-project automation.

## Context

GCP HCP projects require **CMDB Application Code** and **Cost Center** Tags for corporate compliance and cost attribution. The approach must cover existing and future projects consistently, regardless of how they are provisioned.

- **Problem Statement**: Ensure all GCP HCP projects have the correct required Tags throughout their lifecycle.
- **Constraints**: Resource Manager Tags and project labels are independent systems; labels do not satisfy the Tag requirement. Tag definitions must be created at the organization level, and accounting values must reflect the applicable corporate allocations.

## Alternatives Considered

1. **Folder bindings with inheritance (selected)**
   - **Pros**: Covers existing and future descendant projects regardless of provisioning tool; uses native hierarchy rather than a discovery loop; requires only three bindings for the baseline policy; concentrates reviewed exceptions at accounting boundaries.
   - **Cons**: Depends on correct folder placement; descendant bindings can override defaults; moving projects or changing an ancestor binding changes effective accounting values. Consumers that require direct bindings must be checked separately.
2. **Direct project bindings managed in Terraform**
   - **Pros**: Explicit desired values per project, reviewable plans, and clear state ownership. Existing projects need not be imported merely to manage their bindings.
   - **Cons**: Requires maintaining/discovering every project and importing already-existing bindings when taking ownership. Projects created outside the configured inventory remain uncovered until an apply. Repeats shared values across projects.
3. **Periodic discovery and remediation using cron or a Kubernetes CronJob**
   - **Pros**: Can discover projects created by any tool and apply complex per-project mappings. Can begin in report-only mode.
   - **Cons**: Introduces a compliance delay, custom code, credentials, retries, scheduling, monitoring, and ongoing API calls. Must distinguish inherited values and legitimate overrides, and can fight Terraform or administrator-managed bindings. Cloud Custodian's documented GCP project actions manage labels; native Tag-binding support was not established, so its labeling policies are not a drop-in solution.
4. **Event-driven tagging on project creation**
   - **Pros**: Can remediate new projects sooner than a periodic scan and select values dynamically.
   - **Cons**: Requires event delivery, execution infrastructure, retries, and monitoring; still needs a backfill and reconciliation strategy for missed events and moves. Unnecessary complexity when values follow the folder hierarchy.
5. **Manual per-project bindings through the Console or gcloud**
   - **Pros**: Simple for a one-off correction and does not require Terraform ownership of the project.
   - **Cons**: Repetitive, easy to miss new projects, and difficult to keep consistent or reconstruct. Suitable only for approved recovery or migration, not steady-state management.
6. **Config Connector reconciliation of individual bindings**
   - **Pros**: Declarative continuous reconciliation of `TagsTagBinding` resources and GitOps integration.
   - **Cons**: Still requires project discovery or explicit inventory, adds a cluster dependency for organizational accounting, and puts foundational folder policy outside the established Terraform swim lane. Do not introduce a second lifecycle owner for the same binding.

## Decision Rationale

* **Justification**: The accounting boundary already matches the environment-first folder hierarchy. Native inheritance supplies defaults to every descendant without needing to know when or how a project is created.
* **Evidence**: Google documents [Tag inheritance](https://docs.cloud.google.com/resource-manager/docs/tags/tags-overview) and [folder Tag bindings](https://docs.cloud.google.com/resource-manager/docs/tags/tags-creating-and-managing). This extends the existing [folder/project hierarchy](gcp-folder-project-hierarchy.md) and follows the [Terraform infrastructure swim lane](../automation/deployment-tooling-swim-lanes.md).
* **Comparison**: Per-project declarative tools and scheduled/event-driven jobs can achieve the same values but duplicate hierarchy information and require additional inventory or execution machinery. Folder inheritance is sufficient for the stated uniform defaults and one production exception; use more granular bindings only for approved accounting exceptions.

## Consequences

### Positive

* Existing and future GCP HCP projects inherit the required values without project-level backfill or a tagging cron job.
* Non-Terraform projects receive the same effective Tags as Terraform-provisioned projects.

### Negative

* Folder moves become accounting changes and require review of effective Tags.
* A mistaken ancestor binding has a broad blast radius; more-specific bindings can silently mask it.
* Adoption depends on policy-owner acceptance of inheritance and confirmation of accounting exceptions and management permissions.

## Cross-Cutting Concerns

### Security

* Restrict Tag definition and binding changes to authorized administrators. Accounting Tags can also be referenced by IAM policies, so check for authorization impacts before changing them.

### Cost and Operability

* Folder moves and more-specific bindings can change effective accounting values. Review these changes and verify the resulting effective Tags.
* Confirm that corporate compliance and billing reports recognize inherited Tags; preserve existing labels where other consumers still require them.

## Proposed Binding Layout

This solution assumes projects reside beneath the folder corresponding to their accounting allocation: production projects are under `GCP HCP Production`, while projects requiring the default cost center reside elsewhere under `GCP HCP`. It also relies on compliance checks accepting inherited effective Tags.

Tag definitions live under organization `gcp.redhat.com` (`428383927003`). The following names describe accounting fields, not yet-confirmed API key short names:

```text
Tag definitions: CMDB Application Code and Cost Center

gcp.redhat.com (organization: 428383927003)
└── Hybrid Cloud Management (folder: 240634451310)
    │
    ├── GCP HCP (folder: 405445313657) BIND: CMDB Application Code = OSD-005; BIND: Cost Center = 732
    │   │
    │   ├── GCP HCP Production (folder: 294975243936) INHERIT: CMDB Application Code = OSD-005; BIND: Cost Center = 145 (overrides inherited 732)
    │   │   │
    │   │   └── gcp-hcp-prd-global EFFECTIVE: CMDB Application Code = OSD-005; Cost Center = 145
    │   │
    │   ├── GCP HCP Development INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │   │
    │   │   └── dev-project EFFECTIVE: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   ├── GCP HCP Integration INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   ├── GCP HCP Hypershift CI INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   ├── GCP HCP Stage INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   ├── GCP HCP Platform CI INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   ├── GCP HCP Tooling INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │   │
    │   └── GCP HCP Commons INHERIT: CMDB Application Code = OSD-005; Cost Center = 732
    │
    └── OpenShift Dedicated (outside this binding scope)
```

An **effective Tag** is the value a resource receives either from a direct binding or through its ancestors. For a given key, a more-specific binding overrides the inherited value: production inherits the application code from GCP HCP but replaces the cost center. These inherited values are not copied into direct bindings on every project. Newly created descendant folders and projects receive them through the same hierarchy.

## Completeness and Validation

For the GCP HCP subtree, the proposal covers all existing and future descendant projects, regardless of provisioning tool, **provided** that the two defaults apply, production projects stay under the Production folder, no conflicting descendant overrides exist, and the compliance consumer accepts inherited Tags. Under those conditions, no per-project binding writer or periodic discovery is necessary for coverage.

It does **not** by itself complete the organization-wide tagging requirement. The sibling `OpenShift Dedicated` subtree and any other projects outside GCP HCP require separate owner coordination and allocation decisions. It also does not prevent new overrides, remove conflicting bindings, govern projects outside the subtree, or prove completeness of billing/reporting consumers.

## References

- [Corporate GCP tagging guidance](https://source.redhat.com/departments/products_and_global_engineering/red_hat_public_cloud_services/public_cloud_services_wiki/resource_tagging_how_to_gcp)
- [Google Cloud Tags overview](https://docs.cloud.google.com/resource-manager/docs/tags/tags-overview)
- [Create and manage Tags](https://docs.cloud.google.com/resource-manager/docs/tags/tags-creating-and-managing)
- [Terraform Tag binding resource](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/tags_tag_binding)
