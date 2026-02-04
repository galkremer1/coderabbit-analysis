# DevLake Integration for CodeRabbit Analysis

This document outlines options for integrating CodeRabbit effectiveness metrics into Apache DevLake.

## Overview

[Apache DevLake](https://devlake.apache.org/) is an open-source dev data platform that ingests data from various DevOps tools and provides analytics dashboards via Grafana. The CodeRabbit analysis script generates CSV data that can be integrated into DevLake using several approaches.

## Integration Options

### Option 1: Direct Database Integration (Recommended)

DevLake uses MySQL or PostgreSQL as its backing database. You can create a custom table and import the CodeRabbit data directly.

**Steps:**

1. Connect to DevLake's database
2. Create a custom `coderabbit_metrics` table
3. Import the CSV data using a script or SQL
4. Create a custom Grafana dashboard to visualize the metrics

**Example Schema:**

```sql
CREATE TABLE coderabbit_metrics (
    id INT AUTO_INCREMENT PRIMARY KEY,
    pr_number INT NOT NULL,
    pr_title VARCHAR(500),
    pr_author VARCHAR(255),
    created_at DATETIME,
    coderabbit_reviewed BOOLEAN,
    total_comments INT DEFAULT 0,
    meaningful_suggestions INT DEFAULT 0,
    false_positives INT DEFAULT 0,
    critical_count INT DEFAULT 0,
    major_count INT DEFAULT 0,
    minor_count INT DEFAULT 0,
    unclassified_count INT DEFAULT 0,
    resolved_comments INT DEFAULT 0,
    positive_reactions INT DEFAULT 0,
    negative_reactions INT DEFAULT 0,
    repo VARCHAR(255),
    analysis_date DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_pr_number (pr_number),
    INDEX idx_created_at (created_at),
    INDEX idx_repo (repo)
);
```

**Import Script Example:**

```bash
#!/bin/bash
# import-to-devlake.sh

CSV_FILE="${1:-coderabbit-report.csv}"
DB_HOST="${DEVLAKE_DB_HOST:-localhost}"
DB_PORT="${DEVLAKE_DB_PORT:-3306}"
DB_NAME="${DEVLAKE_DB_NAME:-lake}"
DB_USER="${DEVLAKE_DB_USER:-merico}"

# Skip header and summary rows, import data
tail -n +2 "$CSV_FILE" | head -n -1 | while IFS=',' read -r pr_number pr_title pr_author created_at reviewed comments meaningful false_pos critical major minor unclassified resolved pos_react neg_react; do
    mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p "$DB_NAME" -e "
        INSERT INTO coderabbit_metrics
        (pr_number, pr_title, pr_author, created_at, coderabbit_reviewed, total_comments,
         meaningful_suggestions, false_positives, critical_count, major_count, minor_count,
         unclassified_count, resolved_comments, positive_reactions, negative_reactions)
        VALUES ($pr_number, '$pr_title', '$pr_author', '$created_at', $reviewed, $comments,
                $meaningful, $false_pos, $critical, $major, $minor, $unclassified,
                $resolved, $pos_react, $neg_react)
        ON DUPLICATE KEY UPDATE
        total_comments = VALUES(total_comments),
        meaningful_suggestions = VALUES(meaningful_suggestions);
    "
done
```

**Pros:**

- Full control over data structure
- Integrates with existing DevLake dashboards
- Can join with other DevLake tables (PRs, commits, etc.)

**Cons:**

- Requires database access
- Custom table maintenance needed
- Schema must be updated if metrics change

---

### Option 2: Grafana CSV/JSON Data Source

Grafana supports external data sources that can read CSV files directly or consume JSON from an API.

**Steps:**

1. Install the [Grafana CSV plugin](https://grafana.com/grafana/plugins/marcusolsson-csv-datasource/)
2. Configure it to read the generated CSV file
3. Build dashboards using the CSV data

**Alternative - JSON API:**

Create a simple service that serves the CSV data as JSON:

```python
#!/usr/bin/env python3
# coderabbit-api.py

from flask import Flask, jsonify
import csv

app = Flask(__name__)

@app.route('/api/coderabbit/metrics')
def get_metrics():
    metrics = []
    with open('coderabbit-report.csv', 'r') as f:
        reader = csv.DictReader(f)
        for row in reader:
            if row['pr_number'] != 'SUMMARY':
                metrics.append(row)
    return jsonify(metrics)

@app.route('/api/coderabbit/summary')
def get_summary():
    with open('coderabbit-report.csv', 'r') as f:
        reader = csv.DictReader(f)
        for row in reader:
            if row['pr_number'] == 'SUMMARY':
                return jsonify(row)
    return jsonify({})

if __name__ == '__main__':
    app.run(host='0.0.0.0', port=8081)
```

**Pros:**

- No database changes needed
- Easy to set up and test
- Can serve multiple CSV files

**Cons:**

- Data lives outside DevLake's schema
- Requires running an additional service (for JSON API)
- Cannot join with other DevLake data

---

### Option 3: DevLake Webhook API

Map CodeRabbit metrics to DevLake's existing webhook endpoints. This is less ideal as the semantic fit is poor.

**Steps:**

1. Create a webhook connection in DevLake Config UI
2. Map CodeRabbit reviews to deployment/incident events
3. Push data via the webhook API

**Example Mapping (Conceptual):**

```bash
# Map each PR review as a "deployment" event
curl -X POST "http://localhost:8080/api/plugins/webhook/1/deployments" \
  -H "Content-Type: application/json" \
  -d '{
    "commit_sha": "'$COMMIT_SHA'",
    "repo_url": "https://github.com/'$REPO'",
    "environment": "coderabbit-review",
    "start_time": "'$CREATED_AT'",
    "end_time": "'$CREATED_AT'"
  }'
```

**Pros:**

- Uses native DevLake APIs
- No custom database tables

**Cons:**

- Semantic mismatch (CodeRabbit data ≠ DORA metrics)
- Limited to deployment/incident model
- Loses granular CodeRabbit-specific metrics

---

### Option 4: Custom DevLake Plugin

Build a proper DevLake plugin for CodeRabbit that integrates natively.

**Required Components:**

1. **Data Collection** - Fetch CodeRabbit data from GitHub API
2. **Data Extraction** - Parse and normalize the data
3. **Domain Layer** - Map to DevLake's domain schema or create custom tables
4. **Dashboard** - Grafana dashboard templates

**Plugin Structure:**

```
plugins/
└── coderabbit/
    ├── api/
    │   └── connection.go
    ├── impl/
    │   └── impl.go
    ├── models/
    │   ├── connection.go
    │   └── coderabbit_review.go
    ├── tasks/
    │   ├── api_collector.go
    │   ├── extractor.go
    │   └── convertor.go
    └── coderabbit.go
```

**Pros:**

- Best integration with DevLake ecosystem
- Reusable across projects
- Native UI configuration

**Cons:**

- Most complex to implement
- Requires Go development knowledge
- Needs DevLake plugin architecture understanding

---

## Recommendation

| Use Case                               | Recommended Option             |
| -------------------------------------- | ------------------------------ |
| Quick standalone dashboard             | **Option 2** (Grafana CSV)     |
| Integration with existing DevLake data | **Option 1** (Direct Database) |
| Team/enterprise deployment             | **Option 4** (Custom Plugin)   |
| Minimal setup, DORA-focused            | **Option 3** (Webhook)         |

For most teams, **Option 1 (Direct Database)** provides the best balance of integration depth and implementation effort. Start with this approach and consider building a proper plugin (Option 4) if CodeRabbit analysis becomes a key metric for your organization.

---

## Grafana Dashboard Example

Once data is in DevLake's database (Option 1), create a dashboard with these panels:

### Panel 1: CodeRabbit Coverage Over Time

```sql
SELECT
  DATE(created_at) as time,
  COUNT(*) as total_prs,
  SUM(CASE WHEN coderabbit_reviewed = 1 THEN 1 ELSE 0 END) as reviewed_prs,
  ROUND(SUM(CASE WHEN coderabbit_reviewed = 1 THEN 1 ELSE 0 END) * 100.0 / COUNT(*), 1) as coverage_pct
FROM coderabbit_metrics
WHERE created_at >= DATE_SUB(NOW(), INTERVAL 30 DAY)
GROUP BY DATE(created_at)
ORDER BY time;
```

### Panel 2: Severity Distribution

```sql
SELECT
  SUM(critical_count) as Critical,
  SUM(major_count) as Major,
  SUM(minor_count) as Minor,
  SUM(unclassified_count) as Unclassified
FROM coderabbit_metrics
WHERE created_at >= DATE_SUB(NOW(), INTERVAL 30 DAY);
```

### Panel 3: True Positive Rate Trend

```sql
SELECT
  DATE(created_at) as time,
  SUM(meaningful_suggestions) as meaningful,
  SUM(false_positives) as false_positives,
  ROUND(SUM(meaningful_suggestions) * 100.0 /
        NULLIF(SUM(meaningful_suggestions) + SUM(false_positives), 0), 1) as tp_rate
FROM coderabbit_metrics
WHERE created_at >= DATE_SUB(NOW(), INTERVAL 30 DAY)
GROUP BY DATE(created_at)
ORDER BY time;
```

### Panel 4: Top Authors by CodeRabbit Feedback

```sql
SELECT
  pr_author,
  COUNT(*) as pr_count,
  SUM(total_comments) as total_feedback,
  SUM(meaningful_suggestions) as addressed
FROM coderabbit_metrics
WHERE created_at >= DATE_SUB(NOW(), INTERVAL 30 DAY)
  AND coderabbit_reviewed = 1
GROUP BY pr_author
ORDER BY total_feedback DESC
LIMIT 10;
```

---

## Resources

- [Apache DevLake Documentation](https://devlake.apache.org/docs/)
- [DevLake Plugin Development Guide](https://devlake.apache.org/docs/DeveloperManuals/PluginImplementation)
- [Grafana CSV Plugin](https://grafana.com/grafana/plugins/marcusolsson-csv-datasource/)
- [DevLake Data Models](https://devlake.apache.org/docs/DataModels/DevLakeDomainLayerSchema)
