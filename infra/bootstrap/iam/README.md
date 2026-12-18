# Permissions of the Terraform user (`DevOpsAdmin`)

The one piece of IAM that Terraform can't create for itself: the permissions of
the user that runs Terraform. Applied **by hand, as root**, in the console.
Everything else IAM-related is in Terraform.

Attached to `DevOpsAdmin`:

| Policy | Type | Gives |
|---|---|---|
| `PowerUserAccess` | AWS managed | Every service **except** IAM, Organizations, account settings (plus creating service-linked roles) |
| `IAMReadOnlyAccess` | AWS managed | Reading IAM (Terraform reads before it changes) |
| `TerraformCaller-Pingboard` | customer managed, [this JSON](TerraformCaller-Pingboard.json) | Writing IAM, but only for `pingboard-*` |

No inline policies, no groups. Description used in the console (`:` and `*` aren't
allowed there): "Terraform user - IAM only for pingboard-+, roles capped by
PowerUserAccess boundary".

## Applying a change (as root, in the console)

The JSON holds `${ACCOUNT_ID}` instead of the real account ID (the repo is public).
Render it, then paste the output as a new policy version
(IAM → Policies → TerraformCaller-Pingboard → Edit → JSON):

    ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text) \
      envsubst '${ACCOUNT_ID}' < infra/bootstrap/iam/TerraformCaller-Pingboard.json

`envsubst` replaces `${VAR}` with the variable's value; the `'${ACCOUNT_ID}'`
argument limits it to that one variable.

## Check it

    bash infra/bootstrap/iam/check-permissions.sh

Read-only: IAM's policy simulator evaluates the user's real policies against
made-up requests (escalation attempts must be denied, what Terraform needs must
be allowed). Rerun it after every permission change.

**Lesson from the first run:** permissions **add up** across *all* of a user's
policies: attached, inline (embedded in the user, not listed among attached
policies) and via groups. An Allow anywhere is enough; only an explicit Deny
overrides it. A careful new policy changed nothing while an old inline policy
still allowed `iam:CreateRole` + `iam:AttachRolePolicy` on `*`. Audit everything
the user has, not just what you add, and test the result instead of reading it.

## How `TerraformCaller-Pingboard` works

- **ManagePingboardRolesOnlyWithBoundary**: create roles named `pingboard-*`
  and change their policies, **only if** the role has the permissions boundary
  `PowerUserAccess`. A boundary is a ceiling: a role can never do more than its
  boundary allows, whatever policies are attached to it.
  Without it, this user could create `pingboard-x` with `AdministratorAccess`,
  assume it and become admin (privilege escalation). With it, any such role is
  capped at PowerUser, i.e. no more than this user already has.
  Terraform must set `permissions_boundary` on every role, or AWS says AccessDenied.
- **ManagePingboardRolesOther**: delete/update/tag those roles, and `PassRole`
  (hand a role to a service, e.g. "this Lambda runs as `pingboard-checker`").
- **ManagePingboardPolicies**: our own policies, named `pingboard-*`.
- **ManageGitHubOidcProvider**: the trust link between GitHub Actions and AWS.
- **ManagePingboardInstanceProfiles**: instance profiles named `pingboard-*`
  (the wrapper that hands a role to an EC2 instance: the monitoring box,
  Phase 6). Putting a role into a profile also needs `iam:PassRole` on that
  role, so only `pingboard-*` roles (capped by the boundary) can go in.
- **NeverEditThisPolicy**: an explicit Deny (always beats Allow): this user can't
  rewrite its own permissions. The policy name deliberately does **not** start
  with `pingboard-`, so the statement above doesn't cover it either.

Grows by phase (Phase 6 added instance profiles for the monitoring box). Each change:
edit this JSON in a PR, then paste it as a new policy version as root.
