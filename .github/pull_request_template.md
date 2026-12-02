## Change

Describe the problem and the resulting behavior.

## Validation

State the checks run and their results, with commands and exit codes.

## Independent review

Tier and reason from `tier.sh` (none, single or council). Per reviewer and
round: harness/model/effort, reviewed commit, finding counts by severity,
and each finding with its disposition. Merging needs every finding above P3
fixed or declined with a reason. The merge hook reads only one line per
reviewer, at the start of a line, with the last commit that reviewer read
and nothing after it: `Reviewed: <harness> <model> @ <commit>`.
