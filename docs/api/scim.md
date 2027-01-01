---
title: SCIM 2.0 API
description: Provision and manage Draftet workspace users and groups with SCIM 2.0.
---

Draftet implements a SCIM 2.0 service provider for automated user and group provisioning from identity providers such as Okta, Microsoft Entra ID, and OneLogin.

To generate a token and configure your identity provider, follow [SCIM 2.0 provisioning](/docs/permissions-and-sso/#scim-20-provisioning).

## Base URL and authentication

- **Base URL:** `https://<your-host>/scim/v2`
- **Authentication:** `Authorization: Bearer <scim_token>` (tokens are scoped to a single workspace and managed in **Settings → Authentication → SCIM 2.0 provisioning**).
- **Content type:** `application/scim+json`

## Discovery endpoints

| Endpoint | Description |
| --- | --- |
| `GET /scim/v2/ServiceProviderConfig` | Supported SCIM capabilities |
| `GET /scim/v2/ResourceTypes` | Available resource types (`User`, `Group`) |
| `GET /scim/v2/Schemas` | Supported SCIM 2.0 schemas |

## Users

| Endpoint | Description |
| --- | --- |
| `GET /scim/v2/Users` | List or filter workspace users (`filter`, `startIndex`, `count`) |
| `POST /scim/v2/Users` | Provision a new workspace member (`201 Created` with `Location` header) |
| `GET /scim/v2/Users/:id` | Fetch a single user |
| `PUT /scim/v2/Users/:id` | Replace a user's attributes |
| `PATCH /scim/v2/Users/:id` | Update user fields, including deactivating (`active: false`) |
| `DELETE /scim/v2/Users/:id` | Remove a user (`204 No Content`) |

## Groups

SCIM groups map directly to Draftet workspace groups and can be bound to spaces and roles under [Permissions, SSO & SCIM](/docs/permissions-and-sso/).

| Endpoint | Description |
| --- | --- |
| `GET /scim/v2/Groups` | List or filter workspace groups |
| `POST /scim/v2/Groups` | Create a new group (`201 Created`) |
| `GET /scim/v2/Groups/:id` | Fetch a group and its members |
| `PUT /scim/v2/Groups/:id` | Replace a group and its member list |
| `PATCH /scim/v2/Groups/:id` | Add, remove, or update group members or display name |
| `DELETE /scim/v2/Groups/:id` | Delete a group (`204 No Content`) |

## Errors

Errors follow RFC 7644 using schema `urn:ietf:params:scim:api:messages:2.0:Error`:

```json
{
  "schemas": ["urn:ietf:params:scim:api:messages:2.0:Error"],
  "status": "404",
  "detail": "User not found"
}
```
