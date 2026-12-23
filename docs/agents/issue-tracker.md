# Issue tracker: GitHub

Issues and specs for this repo live as GitHub issues.
An issue states the outcome and the test, number or screen that proves it. Leave the method open unless it has been decided. Use the `gh` CLI for all operations; skill publish and fetch steps map to `gh issue create` and `gh issue view`. Claude cloud threads refuse `gh issue` and `gh pr`; there, create with `gh api -X POST repos/<owner>/<repo>/issues -f title=TITLE -F body=@FILE` and read with `gh api repos/<owner>/<repo>/issues/42`.

## Pull requests as a triage surface

PRs are not a request surface. GitHub shares one number space across issues and PRs, so resolve a bare `#42` with `gh pr view 42`, then fall back to `gh issue view 42`. `gh api repos/<owner>/<repo>/issues/42` answers for both; a PR's answer has a `pull_request` key.

## Wayfinding operations

Wayfinder uses one issue labelled `wayfinder:map` as the map and GitHub child issues as decision tickets.

- **Map**: one issue labelled `wayfinder:map`, whose body holds Destination, Notes, Decisions so far, Not yet specified and Out of scope.
- **Child ticket**: link it to the map through GitHub's sub-issues endpoint. If sub-issues are unavailable, list it in a task list in the map and put `Part of #<map>` at the top of the child. Apply one of `wayfinder:research`, `wayfinder:prototype`, `wayfinder:grilling` or `wayfinder:task`.
- **Blocking**: prefer native issue dependencies: `gh api --method POST repos/<owner>/<repo>/issues/<child>/dependencies/blocked_by -F issue_id=<blocker-database-id>`, where the database ID comes from `gh api repos/<owner>/<repo>/issues/<number> --jq .id`. If dependencies are unavailable, write `Blocked by: #<number>` in the child body.
- **Frontier**: the first open map child, in map order, with no open blocker or assignee.
- **Claim**: assign the ticket to the driving developer before work begins.
- **Resolve**: post the answer as a resolution comment, close the ticket, then append a one-line gist and link to the map's Decisions so far.
