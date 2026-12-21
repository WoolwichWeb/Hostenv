# Finding and resolving problems in the provider service

This is the stage 1d design. The [stage 5 proposal](provider-service-information-architecture.md)
revises the four pages after the [repeat walkthrough](provider-service-repository-access-assessment.md#repeat-walkthrough-20-december-2026).
It moves the configuration check to Servers and sets out how to
[repeat these tests](provider-service-information-architecture.md#how-to-test-the-design)
with the new layout.

[Open the interactive design](provider-service-usability.html) in a browser.
If the repository viewer shows the HTML source, save the file and open it
locally. Choose a scenario at the top. Reset restores the sample data.
The preview makes no requests and changes no accounts or servers.

## Problem

Administrators come to Projects to find out which websites they manage.
The original page also asked them to interpret repository permissions,
server identities, deployment settings and several independent warnings.
During the [usability exercise](provider-service-repository-access-assessment.md#1d10-usability)
an administrator granted the right permission without understanding the
choice. After the check succeeded they still felt they needed to act.

The service must let an administrator inspect a problem, make an informed
decision and recognise when to stop. A successful submission alone cannot
demonstrate that they understood it.

The [interactive design](provider-service-usability.html) specifies the
order of information, the decisions offered and the separation between
tasks. Compare the service with the corresponding scenario using the
same number of problems. Use real names, current results and the actual
consequences of each decision. The preview stops before trusting a server.
The service must also support that decision and recovery from a failed
comparison.

## Where to find things

| Destination | First view | Further detail |
| --- | --- | --- |
| **Projects** | Which projects the provider uses, whether Hostenv can read them and whether each receives automatic updates. | Add a project, review its access or set up automatic updates. |
| **Deployments** | What is waiting, running or finished. What stopped and which changes or servers are affected. | Recovery, previous events, output and automatic deployment settings. |
| **Servers** | Which servers list Hostenv’s deployment key in the latest settings and which accept connections now. | Review a changed identity, compare fingerprints or set up deployment access. |
| **Repository access** | GitLab accounts and the repositories each project and the provider can read. | Review or remove a permission, inspect dependencies or deliberately review all repositories. |

Projects is the landing page. Under **Server configuration**, show the
GitLab project and branch first. Offer **Check configuration** on both
Projects and Servers. Keep the result and any risk to existing access
visible on both pages. On Projects, link to **View server details**.
On Servers, offer **View individual server results**. For each server,
show whether the latest settings authorise Hostenv’s SSH deployment key
and whether Hostenv can sign in now.

Say when the check is complete and whether it needs any further action.
If Hostenv reads the branch but cannot check the key, say which part
succeeded and keep the problem visible. After a timeout, explain what
remains unknown and why **Check configuration again** gives Hostenv more
time. Keep commit counts, revisions, historical results and diagnostic
output under **Check details**.

On **Deployments**, compare the last successful server deployment from
this branch with the revision Hostenv checked. Say if there is no record
of a successful deployment. Before offering **Enable automatic deployments**
or **Refresh provider webhook**, name the branch and repository. Explain
that outstanding changes can deploy to all servers immediately and offer
a way to inspect the configuration without changing the setting.

Keep links to individual reviews beside the affected task. These layouts
replace the placement of detailed controls on Projects in the
[setup](provider-service-setup.md) and [repository access](provider-service-repository-access.md)
proposals. The underlying checks and permission boundaries still apply.

## Usability requirements

1. **Inspection is safe.** Opening a problem must never grant access,
   trust a server, configure a webhook, retry a deployment or publish a
   change. Give every review a visible way back without changes.
2. **Name the decision.** Say what failed, who or what is affected and
   what the available action will do. Use the names visible to the
   administrator. Keep technical details, revisions and logs available
   on request. Nobody should need to open a log to find the next step.
3. **Explain the consequences before asking.** Identify the repository,
   the project or provider using it, the GitLab account, how long access
   lasts and where to remove it. State whether waiting deployments could
   start automatically. A read-only check and an approval have different
   effects. Name the actual scope of a retry.
4. **Keep independent choices separate.** A link for one permission
   must open only that decision. Omit the checkbox for a single choice.
   Keep bulk approval during initial setup and explicit full reviews.
   Never expand an individual approval to newly discovered dependencies.
   Leave automatic updates and unrelated permissions alone.
5. **Make completion explicit.** Show the confirmed outcome and any
   remaining action for that task. A successful configuration check
   establishes neither current sign-in nor deployment. Show previous
   results as historical if the latest check failed. Keep partial
   successes visible. Refreshing must not resubmit an approval.
6. **Support interruption and return.** Keep unresolved problems visible.
   Preserve focus and selections during background updates. Announce
   meaningful status changes once. A transient notification cannot be
   the only record of a decision or a failure.
7. **Keep the interface legible.** Use clear headings, plain British
   English, visible keyboard focus, meaningful link names and text
   independent of colour. Keep normal text at a readable size. At 320
   CSS pixels, long addresses, fingerprints and instructions wrap without
   changing copied values. Only diffs and logs may scroll horizontally.
8. **Help people who open the wrong task.** Name the operation each
   problem blocks. When both server sign-in and the configuration check
   need attention, explain that Hostenv can read the settings on GitLab
   without signing in to a server. From a changed key, offer a direct
   route to the configuration check and a way to leave the key unchanged.
   Keep the old and new fingerprints visible. Open the comparison form
   only when the administrator chooses to investigate the replacement
   using an independent server console.
9. **Start with an overview.** Each main destination must answer the
   question in its first view without starting a task. A list of servers
   awaiting verification is a reason to offer a review. It must never
   open a comparison on the administrator's behalf. Keep optional setup,
   commands and publication forms out of the overview.
10. **Give each decision its own screen.** Show the affected item, why
    it matters, the consequences, the action and a way back. A link from
    a warning must lead directly to the named decision. Returning to a
    list must never choose the next item automatically. Hide unrelated
    controls even when several decisions are outstanding.
11. **Use the administrator's words first.** Keep names short where they
    are unique. Disambiguate identical names before asking anyone to
    choose. Confirm the full address on the decision screen. Keep pin
    names, full revisions, logs and commands available where someone
    investigating a problem will need them.

## Several problems at once

Show one persistent summary on Projects when decisions are required.
Keep each impact and recovery link together. Show relevant problems again
where they prevent an action. Avoid a succession of pop-ups or a separate
inbox that the administrator has to remember to visit.

- Show a service-wide hold first. During a stalled move explain which
  operations have paused and provide a route to recovery. A changed
  server identity remains visible for investigation.
- Group symptoms only when the same decision addresses them. An expired
  GitLab connection can affect eight repositories but needs one sign-in.
  Two projects using the same library still have separate permissions.
  Count a deployment waiting for both a key and a permission only once.
- Give independent problems separate routes. When one action depends on
  another, explain the dependency. Keep a large group of affected servers
  expandable and let the administrator inspect each changed key directly.
- Keep automatic retries out of the action count. Say whether the service
  or the open page will retry and when. Show the recovery step if an
  attempt needs intervention. An optional setting being off is normal.
- Reassess after each decision. For example, after reading the settings,
  show **Server configuration checked** and the result. If web-07 still
  needs an identity check, name it separately and keep its deployment
  on hold. Do not direct the administrator to repeat a successful check.

## Acceptance tests

These scenarios supplement [1d.10](provider-service-repository-access.md#stage-1d-acceptance-criteria)
and the [setup browser tests](provider-service-setup.md#usability-acceptance-tests).
Use the running service and check the saved state after each decision.
For the overview and decision screens, compare the visible controls as
well as the outcome with the interactive design. Test both the first
visit and a return after a decision.

| ID | Exercise | Required outcome |
| --- | --- | --- |
| UX.01 | Inspect two projects with opposite access and update settings. | Identify both settings unaided. Explain why notifications can arrive while applying changes requires read access. |
| UX.02 | Open a blocked configuration check, cancel and return. Then approve only the server settings. | Predict the account, scope and effect before submitting. Only the intended permission changes. Recognise when the automatic check is complete. |
| UX.03 | Repeat with a changed key and a waiting deployment. | Find both problems. Resolve either available task independently. The remaining problem stays visible. No unrelated key is trusted. |
| UX.04 | Compare one expired sign-in, a temporary outage and a stalled move. | Distinguish one shared decision, work that will retry and work requiring manual recovery. Identify what remains available. |
| UX.05 | Repeat with waiting work and with an empty queue. | Before approval, tell whether a deployment could resume. Distinguish successful access from a completed deployment. |
| UX.06 | Use the keyboard, a 320-pixel viewport and a desktop viewport without colour. Reload after completion. | Reach every decision, read identifiers and return without losing the confirmed state or submitting twice. |
| UX.07 | Start at the changed server key while trying to resolve a blocked configuration check. | Reach the repository review without comparing or approving a key. Cancelling leaves both issues open. Approving the settings alone leaves the saved key untouched. |
| UX.08 | Visit all four destinations with a blocked check and several unverified servers. | Projects shows the issues, project table and server configuration summary in that order. Servers distinguishes the configuration from current sign-in. No comparison form, command or publication action opens automatically. Deployments shows the queue before optional settings. Repository access groups permissions by who uses them. |
| UX.09 | Open a changed key directly, then use Back, reload the review and return to Servers. | Only the named server's review is visible. The address and both fingerprints are readable. No other server opens and no key changes. A change of destination invalidates the old comparison. |
| UX.10 | Review one permission, then deliberately open a full review from Repository access. | Only the full review offers bulk selection. The individual decision offers no path that changes the scope in place. A successful check confirms which repository Hostenv can read and for whom. Any unrelated problem is explicitly separate. |
| UX.11 | Inspect deployment settings, then cancel. Inspect the provider revision and individual project inputs. | Identify the branch and explain that enabling or refreshing automatic deployments can deploy outstanding changes to all servers immediately. Return to the configuration without changing the webhook, retrying or deploying. |
| UX.12 | After a push to GitLab, check the server configuration from Projects and find the individual results. | Identify the branch and whether Hostenv has seen the change. Find each server’s result without repeating the check. Recognise when the check is complete without trying to fetch changes or enable automatic deployments. |
| UX.13 | Return to Servers after an automatic check times out. Repeat the check successfully. | Explain what remains unknown, why a manual check helps and whether it deploys changes. Recognise when to stop. Distinguish the settings on GitLab, current sign-in and the last recorded deployment without opening technical details. |

Ask an administrator unfamiliar with Hostenv to think aloud without a
tour or prompts identifying controls. Ask what they expect before acting,
what alternatives they see and how they know when to stop. Record hints,
unintended actions, uncertainty and confidence alongside the resulting
service state. A task completed only with a hint or by guessing fails
the unaided exercise. Automated checks must be reported separately.

## Evidence behind the design

A [dashboard study](https://journals.sagepub.com/doi/abs/10.1177/10711813261484494)
supports grouping related information. A [study of disclosure designs](https://arxiv.org/abs/2603.13747)
found that layout changes did not consistently improve understanding.
[Research on permission awareness](https://florian-alt.org/papers/winterhalter2026soups/)
supports making current permissions easy to inspect.
[Department for Education research on task visibility](https://design-histories.education.gov.uk/trs-console/iterating-task-visibility-and-management-designs)
informs the distinction between queued work, work on hold and past results.
The [GOV.UK guidance on details](https://design-system.service.gov.uk/components/details/)
supports keeping recovery steps visible and offering command output on request.
[GOV.UK guidance on notifications](https://design-system.service.gov.uk/components/notification-banner/)
and [W3C guidance on status messages](https://www.w3.org/WAI/WCAG22/Understanding/status-messages.html)
inform the warning and progress requirements. The Hostenv exercise tests
the specific navigation and wording.
