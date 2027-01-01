---
title: Permissions, SSO & SCIM
description: How Draftet's 3-layer permission model works, space inheritance vs. restricted items, custom roles, OIDC SSO, and SCIM 2.0 provisioning.
---

Manage people, roles, spaces, and authentication under **Settings → People & access** and **Settings → Authentication**.

## The 3-layer permission model

Effective access on any page, table, channel, app, or agent comes from three layers evaluated together:

1. **Account type** (`Owner`, `Member`, or `Guest`):
   - **Owner:** full access to all shared spaces, restricted items inside shared spaces, and all workspace settings.
   - **Member:** sees spaces granted to **Everyone in workspace**, plus direct and group shares.
   - **Guest:** sees only items explicitly shared with them or their group.
2. **Space and resource bindings:** every item lives in a **Space** (a member's **Private** space or a shared space) and inherits access from its parent page and space by default.
3. **Workspace-wide role grants:** workspace-level admin rights delegated without making someone a full Owner.

## Key permission rules and gotchas

### New spaces start owner-only

Creating a new shared space under **Settings → People & access → Spaces** does not expose it to members until you add at least one access rule (a person, group, or **Everyone in workspace** with a role).

### Inherited vs. Restricted items

Opening **Share** on any item lets you switch it from inherited access to **Restricted**, which breaks inheritance so only explicitly listed people and groups can open it. In shared spaces, workspace **Owners** still retain access so restricted content cannot become orphaned.

### Moving between spaces

Moving an item to another space (**Share → Inherited access → Move space**) requires permission to manage access on that item. All nested sub-pages move with it and immediately inherit the destination space's rules.

### Sub-page sharing trap

:::caution
Sharing a page shares all nested sub-pages by default. To share only the top page, click **Applies to sub-pages · change** and untick **Include nested sub-pages** before confirming.
:::

### Workspace-wide grants vs. space roles

Built-in roles are **Viewer** (read-only), **Editor** (read, edit, delete content, post messages, share), and **Space Admin** (Editor plus managing space access and moderating others' messages). Custom roles can combine any subset of capabilities, and changes apply immediately to all existing bindings.

Workspace-level capabilities (**Invite members**, **Manage groups**, **Manage roles**, **Manage apps**, **Manage workspace**, **Browse member directory**) only work when assigned under **Roles → Workspace-wide role grants**. Assigning a role containing those capabilities on a single space has no effect.

By default, **Everyone in workspace · Viewer** sits in workspace-wide grants so members can see the member directory.

### Inspecting effective access

If you can manage access on an item, open **Share → Check a person's access** and pick a user. Draftet explains their exact effective capabilities and which space, group, or direct rule granted or denied them.

## Member lifecycle and storage caps

- Manual **Active** accounts require passwords of at least 12 characters unless signing in via SSO.
- Resetting a user's password or revoking a session immediately signs that device out and stops push delivery.
- Under **Settings → Storage → Spaces & members**, admins can view total bytes per member's **Private** space (never private titles or file names) and configure optional MB **Personal space caps**. Items in Trash still count toward storage until permanently purged (default retention is 30 days under **Settings → General**).

## OIDC single sign-on

Works with any OpenID Connect provider (Okta, Microsoft Entra ID, Authentik, Keycloak, Google Workspace).

1. Under **Settings → Authentication**, create a draft connection and copy its **Redirect URI** into your identity provider.
2. Enter your provider's **Issuer URL**, **Client ID**, and **Client secret**, then save.
3. Click **Test connection** and complete a live login. Draftet blocks activation until a test sign-in succeeds.
4. Click **Activate**.

Useful options:

- **Create members on their first successful sign-in** enables just-in-time account creation without pre-provisioning.
- **Advanced OIDC options** overrides non-standard claim names or extra auth parameters.
- **Group claim mappings** maps exact IdP group names to Draftet groups (verify with **Preview**). Group memberships sync on sign-in and preserve manually added members.

### Enforce SSO (Require SSO)

Setting **Sign-in policy** to **Require SSO** previews everyone who will be signed out or has not yet linked an SSO identity, then immediately revokes active non-owner password sessions.

- Users sign back in via SSO as long as their provider returns a matching verified email.
- **Workspace owners always keep password sign-in** as a break-glass fallback in case the IdP is misconfigured.

## SCIM 2.0 provisioning

Under **Settings → Authentication → SCIM 2.0 provisioning**, copy the **SCIM base URL** (`https://<your-host>/scim/v2`) and generate a bearer token (shown once) to configure in your identity provider. Revoke tokens from the same list to stop syncing.

For endpoints, payloads, and RFC 7644 error responses, see the [SCIM 2.0 API reference](/docs/api/scim/).
