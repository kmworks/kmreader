---
name: changelog
description: Generate App Store changelog text from commits and their pull request summaries between the latest tag and HEAD. Use PR summaries as the primary source of what changed, keep user-facing language, sectioned plain text, and exclude technical implementation details.
---

# Changelog

Generate App Store changelog content for end users.

## When To Use

- The user asks for a release changelog.
- The user asks to summarize recent changes for App Store update notes.
- The task is to convert git commits into user-facing release notes.

## Source Range

Use commits from the latest tag to `HEAD`.

```bash
latest_tag=$(git describe --tags --abbrev=0)
git log "${latest_tag}..HEAD" --pretty=format:'%H%x09%s'
```

If no tag exists, use full history and state that assumption.

## Read Each Commit's PR Summary

Commit bodies on `main` are not always reliable release notes: some squash merges keep the auto-generated branch commit list instead of a written summary. Always read the corresponding pull request's summary for each commit that has one, and treat the PR body as the primary source of what actually changed.

1. Resolve the repository once:

```bash
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
```

2. Extract the PR number from a trailing `(#N)` in the commit subject (`\(#([0-9]+)\)$`). If the subject has no `(#N)`, look up the merged PR associated with the commit SHA:

```bash
gh api "repos/${repo}/commits/${sha}/pulls" --jq 'map(select(.merged_at != null))[0].number // ""'
```

If that prints an empty string, no merged PR is associated with the commit; use step 4.

3. Fetch the PR title and body (fetch unique PR numbers once per range):

```bash
gh pr view "$number" --json number,title,body
```

4. Only when `gh` is unavailable or a commit has no associated pull request (for example a local-only commit), fall back to its commit body:

```bash
git show -s --pretty=format:'%s%n%b' "$sha"
```

Skip version-bump commits (`chore: incr build ver ...`, `make bump`) and ignore raw lists of branch commit subjects.

## Content Rules

- Base each entry on the user-visible behavior described in the PR summary (or fallback commit body), never on branch commit titles or the PR's `## Validation` checklist.
- Write for end users in friendly, clear product language.
- Organize output into sections.
- Output plain text only, optimized for copy.
- Do not include emoji.
- Do not include technical implementation details.

## Writing Style

- Focus on user-visible improvements and behavior changes.
- Merge related commits and pull requests into one coherent item.
- Remove internal terms, file names, class names, PR numbers, and refactor-only details.
- Keep each bullet concise and meaningful.

## Output

Default output is changelog text only.

If the user asks to update a file, write the final content to `APP_STORE_CHANGELOG.txt`.
