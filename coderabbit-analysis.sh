#!/usr/bin/env bash
#
# CodeRabbit Effectiveness Analyzer
# Analyzes CodeRabbit bot activity on GitHub PRs and generates a CSV report
#
# Usage:
#   ./scripts/coderabbit-analysis.sh [OPTIONS]
#   Options: --days N, --repo OWNER/REPO, --output FILE, --merged-only, --all-prs, --include-unclassified
#
# Requirements:
#   - gh CLI (authenticated)
#   - jq
#

set -euo pipefail

# Default configuration
DAYS=30
REPO=""
OUTPUT=""
MERGED_ONLY=true  # Only analyze merged PRs by default
INCLUDE_UNCLASSIFIED=false  # Skip unclassified comments by default
CODERABBIT_USER="coderabbitai[bot]"
CODERABBIT_USER_GRAPHQL="coderabbitai"  # GraphQL returns without [bot] suffix

# Colors for terminal output (stderr only)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

#######################################
# Logging functions (output to stderr)
#######################################
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1" >&2
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1" >&2
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

#######################################
# Parse command line arguments
#######################################
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --days)
                DAYS="$2"
                shift 2
                ;;
            --repo)
                REPO="$2"
                shift 2
                ;;
            --output)
                OUTPUT="$2"
                shift 2
                ;;
            --merged-only)
                MERGED_ONLY=true
                shift
                ;;
            --all-prs)
                MERGED_ONLY=false
                shift
                ;;
            --include-unclassified)
                INCLUDE_UNCLASSIFIED=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
}

show_help() {
    cat >&2 << EOF
CodeRabbit Effectiveness Analyzer

Usage: $(basename "$0") [OPTIONS]

Options:
    --days N              Number of days to analyze (default: 30)
    --repo OWNER/REPO     Repository to analyze (default: detect from git remote)
    --output FILE         Output file (default: stdout)
    --merged-only         Only analyze merged PRs (default: enabled)
    --all-prs             Analyze all PRs (merged, closed, and open)
    --include-unclassified Include comments without severity classification (default: skip)
    --help, -h            Show this help message

Examples:
    $(basename "$0") --days 30 --repo kubevirt/kubevirt-plugin
    $(basename "$0") --all-prs --days 7
    $(basename "$0") > coderabbit-report.csv
EOF
}

#######################################
# Detect repository from git remote
#######################################
detect_repo() {
    if [[ -n "$REPO" ]]; then
        echo "$REPO"
        return
    fi
    
    local remote_url
    remote_url=$(git remote get-url origin 2>/dev/null || echo "")
    
    if [[ -z "$remote_url" ]]; then
        log_error "Could not detect repository. Please specify with --repo"
        exit 1
    fi
    
    # Extract owner/repo from various URL formats
    if [[ "$remote_url" =~ github\.com[:/]([^/]+)/([^/.]+)(\.git)?$ ]]; then
        echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    else
        log_error "Could not parse repository from remote URL: $remote_url"
        exit 1
    fi
}

#######################################
# Check dependencies
#######################################
check_dependencies() {
    local missing=()
    
    if ! command -v gh &> /dev/null; then
        missing+=("gh")
    fi
    
    if ! command -v jq &> /dev/null; then
        missing+=("jq")
    fi
    
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        exit 1
    fi
    
    # Check gh authentication
    if ! gh auth status &> /dev/null; then
        log_error "gh CLI is not authenticated. Run 'gh auth login' first."
        exit 1
    fi
}

#######################################
# Severity Classification
# Returns: critical, major, minor, or unclassified
# 
# First checks for CodeRabbit's own severity indicators:
#   - _⚠️ Potential issue_ | _🔴 Critical_ → critical
#   - _⚠️ Potential issue_ | _🟠 Major_ → major
#   - _⚠️ Potential issue_ | _🟡 Minor_ → minor
# Falls back to keyword-based classification if not found
#######################################
classify_severity() {
    local comment_body="$1"
    
    # Check for CodeRabbit's severity indicators (primary method)
    # These appear as: _⚠️ Potential issue_ | _🔴 Critical_
    if echo "$comment_body" | grep -q "🔴 Critical"; then
        echo "critical"
        return
    fi
    
    if echo "$comment_body" | grep -q "🟠 Major"; then
        echo "major"
        return
    fi
    
    if echo "$comment_body" | grep -q "🟡 Minor"; then
        echo "minor"
        return
    fi
    
    # Fallback: keyword-based classification for comments without CodeRabbit severity tags
    local body_lower
    body_lower=$(echo "$comment_body" | tr '[:upper:]' '[:lower:]')
    
    # Critical patterns (fallback)
    local critical_patterns="security|vulnerability|crash|memory.?leak|sql.?injection|xss|cross.?site|authentication|authorization|race.?condition|deadlock|data.?loss|buffer.?overflow|injection|exploit|privilege|unsafe|dangerous"
    
    if echo "$body_lower" | grep -qE "$critical_patterns"; then
        echo "critical"
        return
    fi
    
    # Major patterns (fallback)
    local major_patterns="bug|error|incorrect|wrong|missing|performance|inefficient|deprecated|breaking.?change|regression|failure|exception"
    
    if echo "$body_lower" | grep -qE "$major_patterns"; then
        echo "major"
        return
    fi
    
    # Default to unclassified (summaries, walkthroughs, etc.)
    echo "unclassified"
}

#######################################
# Detect if a comment is a meaningful suggestion
# A meaningful suggestion is one that was addressed and acknowledged
#######################################
is_meaningful_suggestion() {
    local comment_body="$1"
    local is_resolved="$2"
    local has_followup="$3"
    
    # Check if it contains a suggestion block
    if ! echo "$comment_body" | grep -q '```suggestion'; then
        echo "false"
        return
    fi
    
    # Meaningful if resolved or has positive followup
    if [[ "$is_resolved" == "true" ]] || [[ "$has_followup" == "true" ]]; then
        echo "true"
    else
        echo "false"
    fi
}

#######################################
# Check if CodeRabbit acknowledged a fix in follow-up
#######################################
check_followup_acknowledgment() {
    local followup_body="$1"
    local body_lower
    body_lower=$(echo "$followup_body" | tr '[:upper:]' '[:lower:]')
    
    # Patterns indicating acknowledgment
    local ack_patterns="✅|lgtm|addressed|fixed|resolved|looks good|thank you|thanks|great|perfect|correct|done"
    
    if echo "$body_lower" | grep -qE "$ack_patterns"; then
        echo "true"
    else
        echo "false"
    fi
}

#######################################
# Fetch PRs from the repository
#######################################
fetch_prs() {
    local repo="$1"
    local days="$2"
    local since_date
    
    # Calculate date (macOS vs Linux compatible)
    if date -v-1d &> /dev/null 2>&1; then
        # macOS
        since_date=$(date -v-"${days}"d +%Y-%m-%d)
    else
        # Linux
        since_date=$(date -d "${days} days ago" +%Y-%m-%d)
    fi
    
    local state_filter="all"
    local search_query="created:>=$since_date"
    
    if [[ "$MERGED_ONLY" == "true" ]]; then
        state_filter="merged"
        search_query="merged:>=$since_date"
        log_info "Fetching merged PRs from $repo since $since_date..."
    else
        log_info "Fetching all PRs from $repo created since $since_date..."
    fi
    
    gh pr list --repo "$repo" --state "$state_filter" --limit 500 \
        --search "$search_query" \
        --json number,title,author,createdAt,mergedAt,state,closedAt
}

#######################################
# Fetch review comments for a PR (line comments)
#######################################
fetch_review_comments() {
    local repo="$1"
    local pr_number="$2"
    
    gh api "repos/$repo/pulls/$pr_number/comments" --paginate 2>/dev/null || echo "[]"
}

#######################################
# Fetch issue comments for a PR (general comments)
#######################################
fetch_issue_comments() {
    local repo="$1"
    local pr_number="$2"
    
    gh api "repos/$repo/issues/$pr_number/comments" --paginate 2>/dev/null || echo "[]"
}

#######################################
# Fetch review threads with resolution status (GraphQL)
# Note: We don't fetch body here as it can contain control characters that break jq
# Fields:
#   - isResolved: whether the thread is resolved
#   - isOutdated: whether the code the comment references has changed (false positive indicator)
#   - resolvedBy: who resolved the thread
#######################################
fetch_review_threads() {
    local repo="$1"
    local pr_number="$2"
    local owner="${repo%%/*}"
    local name="${repo##*/}"
    
    gh api graphql -f query="
    query {
        repository(owner: \"$owner\", name: \"$name\") {
            pullRequest(number: $pr_number) {
                reviewThreads(first: 100) {
                    nodes {
                        isResolved
                        isOutdated
                        resolvedBy {
                            login
                        }
                        comments(first: 1) {
                            nodes {
                                id
                                author {
                                    login
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    " 2>/dev/null || echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}'
}

#######################################
# Count reactions on a comment
#######################################
count_reactions() {
    local reactions_json="$1"
    local reaction_type="$2"
    
    if [[ -z "$reactions_json" ]] || [[ "$reactions_json" == "null" ]]; then
        echo "0"
        return
    fi
    
    # Handle special characters in reaction names (+1, -1)
    echo "$reactions_json" | jq -r ".[\"$reaction_type\"] // 0" 2>/dev/null || echo "0"
}

#######################################
# Analyze a single PR
#######################################
analyze_pr() {
    local repo="$1"
    local pr_json="$2"
    
    local pr_number
    local pr_title
    local pr_author
    local created_at
    
    pr_number=$(echo "$pr_json" | jq -r '.number')
    pr_title=$(echo "$pr_json" | jq -r '.title' | sed 's/,/;/g' | sed 's/"//g')
    pr_author=$(echo "$pr_json" | jq -r '.author.login')
    created_at=$(echo "$pr_json" | jq -r '.createdAt' | cut -d'T' -f1)
    
    log_info "Analyzing PR #$pr_number: $pr_title"
    
    # Fetch all comment types
    local review_comments
    local issue_comments
    local review_threads
    
    review_comments=$(fetch_review_comments "$repo" "$pr_number")
    issue_comments=$(fetch_issue_comments "$repo" "$pr_number")
    review_threads=$(fetch_review_threads "$repo" "$pr_number")
    
    # Filter CodeRabbit comments
    local cr_review_comments
    local cr_issue_comments
    
    cr_review_comments=$(echo "$review_comments" | jq -c "[.[] | select(.user.login == \"$CODERABBIT_USER\")]")
    cr_issue_comments=$(echo "$issue_comments" | jq -c "[.[] | select(.user.login == \"$CODERABBIT_USER\")]")
    
    # Count basic metrics
    local total_review_comments
    local total_issue_comments
    local total_comments
    
    total_review_comments=$(echo "$cr_review_comments" | jq 'length')
    total_issue_comments=$(echo "$cr_issue_comments" | jq 'length')
    total_comments=$((total_review_comments + total_issue_comments))
    
    # Check if CodeRabbit reviewed this PR
    local coderabbit_reviewed="false"
    if [[ $total_comments -gt 0 ]]; then
        coderabbit_reviewed="true"
    fi
    
    # Initialize counters
    local critical_count=0
    local major_count=0
    local minor_count=0
    local unclassified_count=0
    local suggestions_count=0
    local meaningful_count=0
    local resolved_count=0
    local positive_reactions=0
    local negative_reactions=0
    
    # Build map of resolved threads
    local resolved_threads
    resolved_threads=$(echo "$review_threads" | jq -r '
        .data.repository.pullRequest.reviewThreads.nodes // [] |
        map(select(.isResolved == true)) |
        [.[].comments.nodes[0].id // empty] | 
        join(",")
    ')
    
    # Analyze review comments (line comments)
    while IFS= read -r comment; do
        [[ -z "$comment" ]] && continue
        
        local body
        local comment_id
        local reactions
        
        body=$(echo "$comment" | jq -r '.body // ""')
        comment_id=$(echo "$comment" | jq -r '.id // ""')
        reactions=$(echo "$comment" | jq -c '.reactions // {}')
        
        # Classify severity
        local severity
        severity=$(classify_severity "$body")
        
        # Skip unclassified comments unless --include-unclassified is set
        if [[ "$severity" == "unclassified" ]] && [[ "$INCLUDE_UNCLASSIFIED" == "false" ]]; then
            continue
        fi
        
        case "$severity" in
            critical) ((critical_count++)) ;;
            major) ((major_count++)) ;;
            minor) ((minor_count++)) ;;
            unclassified) ((unclassified_count++)) ;;
        esac
        
        # Check for suggestions
        if echo "$body" | grep -q '```suggestion'; then
            ((suggestions_count++))
            
            # Check if resolved
            local is_resolved="false"
            if echo ",$resolved_threads," | grep -q ",$comment_id,"; then
                is_resolved="true"
                ((resolved_count++))
            fi
            
            # For meaningful detection, we also check thread resolution
            local meaningful
            meaningful=$(is_meaningful_suggestion "$body" "$is_resolved" "false")
            if [[ "$meaningful" == "true" ]]; then
                ((meaningful_count++))
            fi
        fi
        
        # Count reactions
        local plus_one
        local minus_one
        plus_one=$(echo "$reactions" | jq -r '.["+1"] // 0' 2>/dev/null || echo "0")
        minus_one=$(echo "$reactions" | jq -r '.["-1"] // 0' 2>/dev/null || echo "0")
        positive_reactions=$((positive_reactions + plus_one))
        negative_reactions=$((negative_reactions + minus_one))
        
    done < <(echo "$cr_review_comments" | jq -c '.[]')
    
    # Analyze resolved threads for meaningful suggestions
    # Check threads that have CodeRabbit initial comment and are resolved
    # Note: GraphQL returns "coderabbitai" without the [bot] suffix
    # 
    # We distinguish between:
    # - Truly meaningful: resolved AND not outdated (user actually addressed the suggestion)
    # - Outdated resolved: resolved but outdated (false positive - code changed, not really addressed)
    
    local resolved_cr_threads
    resolved_cr_threads=$(echo "$review_threads" | jq -r "
        .data.repository.pullRequest.reviewThreads.nodes // [] |
        [.[] | select(.isResolved == true) | 
         select(.comments.nodes[0].author.login == \"$CODERABBIT_USER_GRAPHQL\")] |
        length
    " 2>/dev/null || echo "0")
    
    # Count truly meaningful (resolved AND not outdated)
    local truly_meaningful
    truly_meaningful=$(echo "$review_threads" | jq -r "
        .data.repository.pullRequest.reviewThreads.nodes // [] |
        [.[] | select(.isResolved == true) | 
         select(.isOutdated == false) |
         select(.comments.nodes[0].author.login == \"$CODERABBIT_USER_GRAPHQL\")] |
        length
    " 2>/dev/null || echo "0")
    
    # Count outdated resolved (false positives)
    local outdated_resolved
    outdated_resolved=$(echo "$review_threads" | jq -r "
        .data.repository.pullRequest.reviewThreads.nodes // [] |
        [.[] | select(.isResolved == true) | 
         select(.isOutdated == true) |
         select(.comments.nodes[0].author.login == \"$CODERABBIT_USER_GRAPHQL\")] |
        length
    " 2>/dev/null || echo "0")
    
    # Update counts - meaningful_count is now truly meaningful (excluding outdated)
    meaningful_count=$truly_meaningful
    resolved_count=$resolved_cr_threads
    local false_positive_count=$outdated_resolved
    
    # Output CSV row
    # meaningful_suggestions = truly addressed (resolved AND not outdated)
    # false_positives = resolved but outdated (code changed, not really addressed)
    echo "$pr_number,\"$pr_title\",$pr_author,$created_at,$coderabbit_reviewed,$total_comments,$meaningful_count,$false_positive_count,$critical_count,$major_count,$minor_count,$unclassified_count,$resolved_count,$positive_reactions,$negative_reactions"
}

#######################################
# Generate summary statistics
#######################################
generate_summary() {
    local total_prs="$1"
    local reviewed_prs="$2"
    local total_comments="$3"
    local meaningful_total="$4"
    local false_positives_total="$5"
    local critical_total="$6"
    local major_total="$7"
    local minor_total="$8"
    local unclassified_total="$9"
    local resolved_total="${10}"
    local days="${11}"
    
    local coverage
    if [[ $total_prs -gt 0 ]]; then
        coverage=$(echo "scale=1; $reviewed_prs * 100 / $total_prs" | bc)
    else
        coverage="0.0"
    fi
    
    local resolution_rate
    local total_severity=$((critical_total + major_total + minor_total))
    if [[ $total_severity -gt 0 ]]; then
        resolution_rate=$(echo "scale=1; $resolved_total * 100 / $total_severity" | bc)
    else
        resolution_rate="0.0"
    fi
    
    # Calculate true positive rate (meaningful / (meaningful + false_positives))
    local true_positive_rate
    local total_resolved=$((meaningful_total + false_positives_total))
    if [[ $total_resolved -gt 0 ]]; then
        true_positive_rate=$(echo "scale=1; $meaningful_total * 100 / $total_resolved" | bc)
    else
        true_positive_rate="0.0"
    fi
    
    # Output summary row aligned with header:
    # pr_number,pr_title,pr_author,created_at,coderabbit_reviewed,total_comments,meaningful_suggestions,false_positives,critical_count,major_count,minor_count,unclassified_count,resolved_comments,positive_reactions,negative_reactions
    echo "SUMMARY,\"Period: ${days} days\",\"PRs: $total_prs\",\"Coverage: ${coverage}%\",\"Reviewed: $reviewed_prs\",$total_comments,$meaningful_total,$false_positives_total,$critical_total,$major_total,$minor_total,$unclassified_total,$resolved_total,\"TP Rate: ${true_positive_rate}%\",\"Res Rate: ${resolution_rate}%\""
}

#######################################
# Main execution
#######################################
main() {
    parse_args "$@"
    check_dependencies
    
    REPO=$(detect_repo)
    log_info "Analyzing repository: $REPO"
    log_info "Time period: last $DAYS days"
    
    # Fetch PRs
    local prs_json
    prs_json=$(fetch_prs "$REPO" "$DAYS")
    
    local total_prs
    total_prs=$(echo "$prs_json" | jq 'length')
    log_info "Found $total_prs PRs to analyze"
    
    if [[ $total_prs -eq 0 ]]; then
        log_warn "No PRs found in the specified time period"
        exit 0
    fi
    
    # Initialize summary counters
    local reviewed_prs=0
    local total_comments=0
    local meaningful_total=0
    local false_positives_total=0
    local critical_total=0
    local major_total=0
    local minor_total=0
    local unclassified_total=0
    local resolved_total=0
    
    # CSV Header
    local csv_output=""
    csv_output+="pr_number,pr_title,pr_author,created_at,coderabbit_reviewed,total_comments,meaningful_suggestions,false_positives,critical_count,major_count,minor_count,unclassified_count,resolved_comments,positive_reactions,negative_reactions"
    csv_output+=$'\n'
    
    # Process each PR
    local pr_count=0
    while IFS= read -r pr; do
        [[ -z "$pr" ]] && continue
        
        ((pr_count++))
        log_info "Processing PR $pr_count of $total_prs..."
        
        local row
        row=$(analyze_pr "$REPO" "$pr")
        csv_output+="$row"$'\n'
        
        # Parse row for summary
        local reviewed
        local comments
        local meaningful
        local false_pos
        local critical
        local major
        local minor
        local unclassified
        local resolved
        
        reviewed=$(echo "$row" | cut -d',' -f5)
        comments=$(echo "$row" | cut -d',' -f6)
        meaningful=$(echo "$row" | cut -d',' -f7)
        false_pos=$(echo "$row" | cut -d',' -f8)
        critical=$(echo "$row" | cut -d',' -f9)
        major=$(echo "$row" | cut -d',' -f10)
        minor=$(echo "$row" | cut -d',' -f11)
        unclassified=$(echo "$row" | cut -d',' -f12)
        resolved=$(echo "$row" | cut -d',' -f13)
        
        if [[ "$reviewed" == "true" ]]; then
            ((reviewed_prs++))
        fi
        total_comments=$((total_comments + comments))
        meaningful_total=$((meaningful_total + meaningful))
        false_positives_total=$((false_positives_total + false_pos))
        critical_total=$((critical_total + critical))
        major_total=$((major_total + major))
        minor_total=$((minor_total + minor))
        unclassified_total=$((unclassified_total + unclassified))
        resolved_total=$((resolved_total + resolved))
        
        # Rate limiting - be nice to GitHub API
        sleep 0.5
        
    done < <(echo "$prs_json" | jq -c '.[]')
    
    # Add blank line before summary
    csv_output+=$'\n'
    
    # Add summary row
    local summary
    summary=$(generate_summary "$total_prs" "$reviewed_prs" "$total_comments" "$meaningful_total" "$false_positives_total" "$critical_total" "$major_total" "$minor_total" "$unclassified_total" "$resolved_total" "$DAYS")
    csv_output+="$summary"
    
    # Output results
    if [[ -n "$OUTPUT" ]]; then
        echo "$csv_output" > "$OUTPUT"
        log_info "Report saved to: $OUTPUT"
    else
        echo "$csv_output"
    fi
    
    # Print summary to stderr
    local coverage_pct
    if [[ $total_prs -gt 0 ]]; then
        coverage_pct=$(echo "scale=1; $reviewed_prs * 100 / $total_prs" | bc)
    else
        coverage_pct="0.0"
    fi
    
    log_info "========================================="
    log_info "Analysis Complete!"
    log_info "========================================="
    log_info "Total PRs analyzed: $total_prs"
    log_info "PRs reviewed by CodeRabbit: $reviewed_prs (${coverage_pct}%)"
    log_info "Total CodeRabbit comments: $total_comments"
    log_info "Meaningful suggestions (truly addressed): $meaningful_total"
    log_info "False positives (outdated/dismissed): $false_positives_total"
    
    # Calculate true positive rate
    local total_resolved=$((meaningful_total + false_positives_total))
    if [[ $total_resolved -gt 0 ]]; then
        local tp_rate
        tp_rate=$(echo "scale=1; $meaningful_total * 100 / $total_resolved" | bc)
        log_info "True positive rate: ${tp_rate}% ($meaningful_total of $total_resolved resolved)"
    fi
    
    log_info "Severity breakdown: Critical=$critical_total, Major=$major_total, Minor=$minor_total, Unclassified=$unclassified_total"
    log_info "Resolved comments: $resolved_total"
}

# Run main
main "$@"
