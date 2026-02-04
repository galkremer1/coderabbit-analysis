# CodeRabbit Effectiveness Analyzer

A bash script that analyzes CodeRabbit bot activity on GitHub Pull Requests and generates comprehensive CSV reports with effectiveness metrics.

## Overview

This tool helps measure how effective CodeRabbit's AI code reviews are by analyzing:

- How many PRs CodeRabbit reviewed
- The severity of issues found (Critical 🔴, Major 🟠, Minor 🟡)
- How many suggestions were truly addressed vs dismissed as outdated
- Resolution rates and true positive rates

## Requirements

- **gh** - GitHub CLI (authenticated)
- **jq** - JSON processor
- **bc** - Basic calculator (usually pre-installed on macOS/Linux)
- **git** - For auto-detecting repository (optional if using `--repo`)

### Installing Dependencies

```bash
# macOS
brew install gh jq

# Ubuntu/Debian
sudo apt-get install gh jq

# Authenticate gh
gh auth login
```

## Installation

```bash
# Copy the script to your project
cp coderabbit-analysis.sh /path/to/your/project/scripts/

# Make it executable
chmod +x /path/to/your/project/scripts/coderabbit-analysis.sh
```

## Usage

### Basic Usage

```bash
# Analyze last 30 days (default), auto-detect repo from git remote
./coderabbit-analysis.sh

# Output to file
./coderabbit-analysis.sh > report.csv

# Specify output file
./coderabbit-analysis.sh --output report.csv
```

### With Options

```bash
# Analyze last 7 days
./coderabbit-analysis.sh --days 7

# Specify repository explicitly
./coderabbit-analysis.sh --repo owner/repo-name

# Full example
./coderabbit-analysis.sh --days 30 --repo kubevirt-ui/kubevirt-plugin --output coderabbit-report.csv
```

### Options

| Option                   | Description                                      | Default                       |
| ------------------------ | ------------------------------------------------ | ----------------------------- |
| `--days N`               | Number of days to analyze                        | 30                            |
| `--repo OWNER/REPO`      | GitHub repository to analyze                     | Auto-detected from git remote |
| `--output FILE`          | Output CSV file path                             | stdout                        |
| `--merged-only`          | Only analyze merged PRs                          | Enabled by default            |
| `--all-prs`              | Analyze all PRs (merged, closed, and open)       | -                             |
| `--include-unclassified` | Include comments without severity classification | Disabled (skip unclassified)  |
| `--help, -h`             | Show help message                                | -                             |

> **Note**: By default, only merged PRs are analyzed and unclassified comments (summaries, walkthroughs) are skipped. Use `--all-prs` to include all PRs and `--include-unclassified` to count all comment types.

## Output Format

### CSV Columns

| Column                   | Description                                                     |
| ------------------------ | --------------------------------------------------------------- |
| `pr_number`              | Pull Request number                                             |
| `pr_title`               | PR title                                                        |
| `pr_author`              | PR author username                                              |
| `created_at`             | PR creation date                                                |
| `coderabbit_reviewed`    | Whether CodeRabbit reviewed this PR (true/false)                |
| `total_comments`         | Total CodeRabbit comments on this PR                            |
| `meaningful_suggestions` | Suggestions truly addressed (resolved AND not outdated)         |
| `false_positives`        | Suggestions dismissed as outdated (code changed, not addressed) |
| `critical_count`         | Critical severity comments (🔴)                                 |
| `major_count`            | Major severity comments (🟠)                                    |
| `minor_count`            | Minor severity comments (🟡)                                    |
| `unclassified_count`     | Comments without severity indicator (summaries, walkthroughs)   |
| `resolved_comments`      | Total resolved CodeRabbit threads                               |
| `positive_reactions`     | +1 reactions on CodeRabbit comments                             |
| `negative_reactions`     | -1 reactions on CodeRabbit comments                             |

### Summary Row

The last row contains aggregated statistics:

```csv
SUMMARY,"Period: 30 days","PRs: 120","Coverage: 99.1%","Reviewed: 119",302,57,45,7,150,25,120,102,"TP Rate: 55.8%","Res Rate: 56.0%"
```

## Metrics Explained

### Severity Classification

Comments are classified using CodeRabbit's built-in severity indicators:

| Severity         | CodeRabbit Indicator                | Description                               |
| ---------------- | ----------------------------------- | ----------------------------------------- |
| **Critical** 🔴  | `⚠️ Potential issue \| 🔴 Critical` | Security issues, potential crashes        |
| **Major** 🟠     | `⚠️ Potential issue \| 🟠 Major`    | Logic errors, bugs, important issues      |
| **Minor** 🟡     | `⚠️ Potential issue \| 🟡 Minor`    | Style suggestions, minor improvements     |
| **Unclassified** | No severity indicator               | Summaries, walkthroughs, general comments |

#### Fallback Classification

If a comment does not contain CodeRabbit's severity indicators, it falls back to keyword-based classification:

| Severity     | Patterns                                                                                  |
| ------------ | ----------------------------------------------------------------------------------------- |
| **Critical** | security, vulnerability, crash, memory leak, race condition, deadlock, SQL injection, XSS |
| **Major**    | bug, error, incorrect, wrong, missing, performance, deprecated, breaking change           |

Comments without matching patterns are classified as **unclassified**.

### Meaningful vs False Positive

- **Meaningful Suggestion**: A CodeRabbit comment that was resolved AND the code it referenced was NOT marked as outdated. This indicates the developer actually addressed the feedback.

- **False Positive**: A CodeRabbit comment that was resolved BUT the code was marked as outdated. This means the code changed for other reasons (refactoring, file deletion, etc.) and the comment was auto-dismissed.

### Key Metrics

| Metric                 | Formula                                        | Interpretation                                      |
| ---------------------- | ---------------------------------------------- | --------------------------------------------------- |
| **Coverage**           | PRs reviewed / Total PRs                       | How consistently CodeRabbit reviews PRs             |
| **True Positive Rate** | Meaningful / (Meaningful + False Positives)    | Quality of suggestions (higher = more actionable)   |
| **Resolution Rate**    | Resolved / (Critical + Major + Minor comments) | How often severity-tagged suggestions are addressed |

## Example Output

```
[INFO] Analyzing repository: kubevirt-ui/kubevirt-plugin
[INFO] Time period: last 30 days
[INFO] Found 120 PRs to analyze
[INFO] Processing PR 1 of 120...
...
[INFO] =========================================
[INFO] Analysis Complete!
[INFO] =========================================
[INFO] Total PRs analyzed: 120
[INFO] PRs reviewed by CodeRabbit: 119 (99.1%)
[INFO] Total CodeRabbit comments: 302
[INFO] Meaningful suggestions (truly addressed): 57
[INFO] False positives (outdated/dismissed): 45
[INFO] True positive rate: 55.8% (57 of 102 resolved)
[INFO] Severity breakdown: Critical=7, Major=150, Minor=25, Unclassified=120
[INFO] Resolved comments: 102
```

## Rate Limiting

The script includes a 0.5-second delay between PR analyses to be respectful of GitHub's API rate limits. For large repositories with many PRs, the script may take several minutes to complete.

## Troubleshooting

### "gh CLI is not authenticated"

```bash
gh auth login
```

### "Could not detect repository"

Either run the script from within a git repository, or specify the repo explicitly:

```bash
./coderabbit-analysis.sh --repo owner/repo-name
```

### "jq: parse error"

This can happen if CodeRabbit comments contain unusual characters. The script handles most cases, but if you encounter issues, please report them.

## License

MIT License - Feel free to use and modify as needed.
