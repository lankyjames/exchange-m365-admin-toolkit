# Conditional Access and Intune MAM: mobile sign-in failures for third-party apps

A guide and documentation template for a common problem: a Conditional Access (CA) policy for
iOS and Android requires both MFA and an Intune app protection policy, and third-party apps
that use Microsoft Entra ID single sign-on fail on mobile devices even though MFA succeeds.

Replace the bracketed placeholders with your own policy names and keep the tables up to date
so the next person can follow the same steps. Screenshot placeholders show what to capture.

## 1. How the setup works

| Component | Portal | Purpose |
|---|---|---|
| App protection policy (Intune MAM) | Microsoft Intune admin center | Defines which apps are protected and which data protection rules apply (PIN, copy/paste, save-as restrictions) |
| Conditional Access policy | Microsoft Entra admin center | Decides at sign-in whether access is allowed and which controls must be satisfied |

> The app protection policy protects data inside supported apps. Conditional Access decides
> whether a sign-in is allowed. The app protection policy does not block sign-ins by itself.

```text
User signs in to a mobile app
  -> Entra ID evaluates Conditional Access
  -> Grant control 1: authentication strength (MFA)
  -> Grant control 2: Require app protection policy
       -> satisfied only if the app supports Intune app protection
          AND an app protection policy targets the app and the user
  -> Access allowed only if all required controls are satisfied
```

`Require app protection policy` can only be satisfied by apps that integrate the Intune App
SDK (or are wrapped) **and** are targeted by an app protection policy assigned to the user.
Many third-party apps support Entra ID SSO but not Intune app protection.

*Screenshot placeholder: diagram of mobile sign-in, Conditional Access and app protection policy.*

## 2. Current configuration (fill in)

### 2.1 Conditional Access policy

- Name: `[Require app protection policy for mobile devices]`
- Location: Entra admin center > Protection > Conditional Access > Policies
- State: `[On / Report-only]`

| Setting | Value |
|---|---|
| Included users and groups | `[groups]` |
| Excluded users and groups | `[break-glass accounts, service accounts, ...]` |
| Target resources (include) | `[All resources / selected apps]` |
| Target resources (exclude) | `[apps that cannot satisfy app protection, see section 5]` |
| Device platforms | Android, iOS |
| Client apps | `[Browser / Mobile apps and desktop clients]` |
| Grant | Require authentication strength: Multifactor authentication; Require app protection policy |
| For multiple controls | Require all the selected controls |

*Screenshot placeholders: policy list; Users include/exclude; Target resources include and
exclude; Conditions > Device platforms; Conditions > Client apps; Grant settings showing both
controls and "Require all the selected controls".*

### 2.2 App protection policies

- Location: Intune admin center > Apps > App protection policies
- iOS/iPadOS policy: `[name]`, Android policy: `[name]`
- Assigned groups: `[groups]`, excluded groups: `[groups]`
- Targeted apps: `[for example Outlook, Teams, OneDrive, SharePoint, Edge, Word, Excel, PowerPoint]`

*Screenshot placeholders: policy list; Assignments; Properties > Apps showing the targeted apps.*

### 2.3 SSO apps known not to be targeted by app protection

| App | Targetable by Intune app protection? | Notes |
|---|---|---|
| `[App name]` | No / Unknown | `[not listed in the policy app picker; not in App protection status]` |

## 3. Failure pattern

Symptoms reported by users:

- "You can't get there from here", or the app redirects to Microsoft Edge and still fails.
- Sign-in works on Windows or macOS but fails on iPhone or Android.
- MFA appears to complete but the app does not open.
- Microsoft apps work while some third-party apps fail.

What the Entra sign-in log shows:

| Field | Value |
|---|---|
| Sign-in error code | `530081` (or a related 5300xx code) |
| Failure reason | Managed browser or Microsoft Edge is required for device registration to succeed |
| Additional details | MFA completed in Azure AD |
| Conditional Access > failed policy > Grant controls | Authentication strength: **Satisfied**; Require app protection policy: **Not satisfied** |

Root cause in one line: **MFA passed, app protection failed.** The app is in scope of a CA
policy that requires app protection, but the app is not protected by (or cannot be protected
by) an Intune app protection policy, and the policy requires all selected controls.

*Screenshot placeholders: the failed sign-in with error code and failure reason; the
Conditional Access tab with the grant control results.*

## 4. Troubleshooting steps

1. **Find the failed sign-in.** Entra admin center > Identity > Monitoring & health >
   Sign-in logs. Filter on the user, Status = Failure, Operating system = iOS or Android, and
   the application. Check both interactive and non-interactive sign-ins.
2. **Read the Conditional Access tab.** Open the failed sign-in > Conditional Access > the
   failed policy > Grant controls. Look for MFA satisfied and app protection not satisfied.
   If a different control failed (compliant device, location, sign-in risk), this guide does
   not apply.
3. **Check whether the app is protected for that user.** Intune admin center > Apps >
   Monitor > App protection status > select the user. If the app is not listed, it is not
   receiving an app protection policy.
4. **Check the policy's app targets.** Intune admin center > Apps > App protection policies >
   `[policy]` > Properties > Apps. Is the app selected? Is it available to select at all?
5. **Check the vendor documentation** for Intune App SDK or app protection support. SSO
   support alone is not enough.
6. **Decide and act** using the table below.

| Finding | Action |
|---|---|
| App supports Intune app protection | Add it to the app protection policy, assign it to a test group, confirm it appears in App protection status, retest |
| App does not support Intune app protection | Exclude it from the CA policy that requires app protection, and protect it with a separate policy (section 6) |
| App still fails after the change | Review the new sign-in log for another failed policy or control |

## 5. Remediation: exclude an app that cannot satisfy app protection

1. Confirm the failed sign-in shows "Require app protection policy: Not satisfied" and that
   MFA completed.
2. Confirm the app is not in App protection status for the user and is not targeted by the
   app protection policy.
3. Entra admin center > Protection > Conditional Access > `[policy]` > Target resources >
   Exclude > Select resources > add the app. Save.
4. Make sure another policy still covers the app (section 6) **before or at the same time as**
   the exclusion, so the app is not left with weaker controls.
5. Ask the user to retest on the mobile device and review the new sign-in log: the app
   protection policy should show as not applied, and the sign-in should succeed.
6. Record the exclusion:

| App | Reason for exclusion | Date | Approved by | Replacement controls |
|---|---|---|---|---|
| `[App name]` | Not targetable by Intune app protection | `[date]` | `[name]` | `[MFA policy / compliant device policy]` |

Validation record:

| Field | Value |
|---|---|
| App tested | `[App name]` |
| User and platform | `[user]`, iOS / Android |
| Date and time | `[date/time]` |
| Result | Success / Failure |
| Previously failing policy | `[policy name]` |
| New Conditional Access result | `[Not applied / Success]` |

*Screenshot placeholders: the exclusion list with the app added; the successful sign-in log
after the change.*

## 6. Recommended long-term design

Apply the app protection requirement only to apps that can satisfy it, and protect other
apps with controls they can meet.

| Policy | Target apps | Grant controls |
|---|---|---|
| 1. Require app protection on mobile | Microsoft 365 apps and other confirmed app-protection-capable apps | Authentication strength (MFA) **and** Require app protection policy |
| 2. Require MFA for third-party mobile apps | SSO apps that cannot use app protection | Authentication strength (MFA) |
| 3. Higher-risk third-party apps | Third-party apps handling sensitive data | MFA **and** Require device to be marked as compliant (only if devices are enrolled in Intune) |

Review exclusions periodically: vendors add Intune SDK support over time, and an app that
becomes capable should move back under policy 1.

## 7. Quick reference

| Term | Meaning |
|---|---|
| MAM | Mobile application management: Intune protection of corporate data inside apps, without full device enrollment |
| App protection policy | Intune policy with data protection rules for supported apps (PIN, encryption, copy/paste and save-as restrictions) |
| Conditional Access | Entra ID policy engine that allows or blocks sign-ins and requires controls |
| Require app protection policy | CA grant control satisfied only by apps protected by an Intune app protection policy |
| Authentication strength | CA grant control that requires specific authentication methods, such as MFA |
| Require all the selected controls | Every selected grant control must be satisfied; one failure blocks the sign-in |

Summary: if MFA succeeded and "Require app protection policy" was not satisfied, the app is in
scope of the app protection CA policy but is not protected by Intune. Either target the app
with an app protection policy (only if it supports it) or exclude it from that CA policy and
cover it with a policy it can satisfy.
