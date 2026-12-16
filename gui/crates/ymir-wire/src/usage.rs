//! The usage page's model: the summary filters and the aggregation of a summary, with the
//! semantics of `ui/app/UsagePage.zig` (`normalize_group_by`, `build_provider_rollups`, the
//! breakdown order).

use crate::types::{
    UsageBreakdownRow, UsageGroupBy, UsageResolution, UsageScope, UsageSummaryResult, UsageWindow,
};

/// The series a chart draws at most; later providers join "Other".
pub const SERIES_MAX: usize = 8;
/// The breakdown rows the table shows.
pub const ROWS_MAX: usize = 50;

/// The windows the page offers, with their labels.
pub const WINDOWS: [(UsageWindow, &str); 5] = [
    (UsageWindow::H24, "Past 24h"),
    (UsageWindow::D7, "7 days"),
    (UsageWindow::D30, "30 days"),
    (UsageWindow::D90, "90 days"),
    (UsageWindow::All, "All time"),
];

/// The local offset `x-ymir/usage.summary` takes, in whole minutes east of UTC, from an offset
/// in seconds east of UTC (`rune::LocalTime::offset`); the client clamps it to the host's range.
pub fn tz_offset_min(offset_seconds: i32) -> i32 {
    offset_seconds / 60
}
/// What the chart and the table measure.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Metric {
    #[default]
    Cost,
    Tokens,
}

/// The summary filters the page sends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Query {
    pub scope: UsageScope,
    pub window: UsageWindow,
    pub group_by: UsageGroupBy,
}

impl Default for Query {
    fn default() -> Query {
        Query {
            scope: UsageScope::Global,
            window: UsageWindow::D30,
            group_by: UsageGroupBy::Model,
        }
    }
}

/// The group-bys a window offers: model or hour for the past day, model or day otherwise.
pub fn groups_for(window: UsageWindow) -> [UsageGroupBy; 2] {
    match window {
        UsageWindow::H24 => [UsageGroupBy::Model, UsageGroupBy::Hour],
        _ => [UsageGroupBy::Model, UsageGroupBy::Day],
    }
}

impl Query {
    /// Sets the window and keeps the group-by one it offers: day and hour swap, any other
    /// falls back to model.
    pub fn set_window(&mut self, window: UsageWindow) {
        self.window = window;
        self.group_by = match (window, self.group_by) {
            (UsageWindow::H24, UsageGroupBy::Day) => UsageGroupBy::Hour,
            (w, UsageGroupBy::Hour) if w != UsageWindow::H24 => UsageGroupBy::Day,
            (_, group) if groups_for(window).contains(&group) => group,
            _ => UsageGroupBy::Model,
        };
    }
}

/// The heading of the breakdown's first column.
pub fn group_heading(group: UsageGroupBy) -> &'static str {
    match group {
        UsageGroupBy::Model => "Model",
        UsageGroupBy::Day => "Day",
        UsageGroupBy::Hour => "Hour",
        UsageGroupBy::Project => "Project",
        UsageGroupBy::Session => "Session",
        UsageGroupBy::Provider => "Provider",
    }
}

/// One provider's share of a summary.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Rollup {
    pub name: String,
    pub cost: f64,
    pub tokens: u64,
    pub sessions: u64,
}

impl Rollup {
    pub fn value(&self, metric: Metric) -> f64 {
        match metric {
            Metric::Cost => self.cost,
            // Token counts stay far below 2^53.
            #[allow(clippy::cast_precision_loss)]
            Metric::Tokens => self.tokens as f64,
        }
    }
}

fn provider_name(provider: &str) -> &str {
    if provider.is_empty() {
        "Unknown"
    } else {
        provider
    }
}

/// The slot of `name`, a new one while there is room, else the last as "Other".
fn slot(out: &mut Vec<Rollup>, name: &str) -> usize {
    if let Some(at) = out.iter().position(|r| r.name == name) {
        return at;
    }
    if out.len() < SERIES_MAX {
        out.push(Rollup {
            name: name.to_owned(),
            ..Rollup::default()
        });
        return out.len() - 1;
    }
    out[SERIES_MAX - 1].name = "Other".into();
    SERIES_MAX - 1
}

/// The providers of a summary, the largest `metric` first: from the daily points when there are
/// some, else from the breakdown rows. Sessions come from the rows, capped at the total.
pub fn provider_rollups(summary: &UsageSummaryResult, metric: Metric) -> Vec<Rollup> {
    let mut out: Vec<Rollup> = Vec::new();
    if summary.daily.is_empty() {
        for row in &summary.rows {
            let at = slot(&mut out, provider_name(&row.provider));
            out[at].cost += row.cost.total;
            out[at].tokens += row.totals.total_tokens;
        }
    } else {
        for point in &summary.daily {
            let at = slot(&mut out, provider_name(&point.provider));
            out[at].cost += point.cost_usd;
            out[at].tokens += point.total_tokens;
        }
    }
    if out.len() == 1 {
        out[0].sessions = summary.totals.sessions_count;
    } else if out.len() > 1 {
        for row in &summary.rows {
            let name = provider_name(&row.provider);
            if let Some(r) = out.iter_mut().find(|r| r.name == name) {
                r.sessions += row.sessions_count;
            }
        }
        if summary.totals.sessions_count > 0 {
            for r in &mut out {
                r.sessions = r.sessions.min(summary.totals.sessions_count);
            }
        }
    }
    out.sort_by(|a, b| b.value(metric).total_cmp(&a.value(metric)));
    out
}

pub fn row_value(row: &UsageBreakdownRow, metric: Metric) -> f64 {
    match metric {
        Metric::Cost => row.cost.total,
        #[allow(clippy::cast_precision_loss)]
        Metric::Tokens => row.totals.total_tokens as f64,
    }
}

/// The indexes in `summary.rows` of the breakdown rows the table shows: the largest `metric`
/// first, at most `ROWS_MAX`.
pub fn breakdown(summary: &UsageSummaryResult, metric: Metric) -> Vec<usize> {
    let rows = &summary.rows;
    let mut order: Vec<usize> = (0..rows.len()).collect();
    order.sort_by(|&a, &b| row_value(&rows[b], metric).total_cmp(&row_value(&rows[a], metric)));
    order.truncate(ROWS_MAX);
    order
}

/// The chart's bars in order: one per local day, or per local hour when the summary's
/// resolution is `hour` (the 24h window), each with its total of `metric`.
pub fn chart_totals(summary: &UsageSummaryResult, metric: Metric) -> Vec<(String, f64)> {
    match summary.resolution {
        UsageResolution::Day => totals(
            summary
                .daily
                .iter()
                .map(|p| (p.day_ymd.as_str(), p.total_tokens, p.cost_usd)),
            metric,
        ),
        // `YYYY-MM-DDTHH:00`, in time order across midnight; the bar shows the hour.
        UsageResolution::Hour => totals(
            summary
                .hourly
                .iter()
                .map(|p| (p.hour_iso.as_str(), p.total_tokens, p.cost_usd)),
            metric,
        )
        .into_iter()
        .map(|(hour, v)| match hour.split_once('T') {
            Some((_, clock)) => (clock.to_owned(), v),
            None => (hour, v),
        })
        .collect(),
    }
}

/// The total of `metric` of each label, in label order.
fn totals<'a>(
    points: impl Iterator<Item = (&'a str, u64, f64)>,
    metric: Metric,
) -> Vec<(String, f64)> {
    let mut bars: Vec<(String, f64)> = Vec::new();
    for (label, tokens, cost) in points {
        #[allow(clippy::cast_precision_loss)]
        let value = match metric {
            Metric::Cost => cost,
            Metric::Tokens => tokens as f64,
        };
        match bars.iter_mut().find(|(seen, _)| seen == label) {
            Some((_, total)) => *total += value,
            None => bars.push((label.to_owned(), value)),
        }
    }
    bars.sort_by(|a, b| a.0.cmp(&b.0));
    bars
}

/// A cost in US dollars as the page writes it.
pub fn cost_text(usd: f64) -> String {
    format!("${usd:.2}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{UsageCostTotals, UsageDailyPoint, UsageHourlyPoint, UsageTokenTotals};

    fn row(
        label: &str,
        provider: &str,
        cost: f64,
        tokens: u64,
        sessions: u64,
    ) -> UsageBreakdownRow {
        UsageBreakdownRow {
            key: label.into(),
            label: label.into(),
            provider: provider.into(),
            totals: UsageTokenTotals {
                total_tokens: tokens,
                ..UsageTokenTotals::default()
            },
            cost: UsageCostTotals { total: cost },
            sessions_count: sessions,
        }
    }

    #[test]
    fn the_window_keeps_a_group_by_it_offers() {
        let mut q = Query::default();
        assert_eq!(
            (q.scope, q.window, q.group_by),
            (UsageScope::Global, UsageWindow::D30, UsageGroupBy::Model)
        );
        q.group_by = UsageGroupBy::Day;
        q.set_window(UsageWindow::H24);
        assert_eq!(q.group_by, UsageGroupBy::Hour);
        q.set_window(UsageWindow::D7);
        assert_eq!(q.group_by, UsageGroupBy::Day);
        q.group_by = UsageGroupBy::Project;
        q.set_window(UsageWindow::D90);
        assert_eq!(q.group_by, UsageGroupBy::Model);
    }

    #[test]
    fn rollups_sum_rows_by_provider_and_cap_sessions() {
        let summary = UsageSummaryResult {
            totals: UsageTokenTotals {
                sessions_count: 3,
                ..UsageTokenTotals::default()
            },
            rows: vec![
                row("a", "anthropic", 1.0, 10, 2),
                row("b", "openai", 4.0, 5, 3),
                row("c", "anthropic", 2.0, 30, 2),
                row("d", "", 0.5, 1, 1),
            ],
            ..UsageSummaryResult::default()
        };
        let by_cost = provider_rollups(&summary, Metric::Cost);
        let names: Vec<&str> = by_cost.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, ["openai", "anthropic", "Unknown"]);
        assert_eq!(by_cost[1].cost, 3.0);
        assert_eq!(by_cost[1].sessions, 3, "4 sessions cap at the total of 3");
        let by_tokens = provider_rollups(&summary, Metric::Tokens);
        assert_eq!(by_tokens[0].name, "anthropic");
        assert_eq!(
            summary.rows[breakdown(&summary, Metric::Cost)[0]].label,
            "b"
        );
    }

    #[test]
    fn daily_points_win_over_rows_and_overflow_joins_other() {
        let daily: Vec<UsageDailyPoint> = (0..10)
            .map(|i| UsageDailyPoint {
                day_ymd: format!("2026-12-{:02}", 10 - i),
                provider: format!("p{i}"),
                total_tokens: 1,
                cost_usd: 1.0,
            })
            .collect();
        let summary = UsageSummaryResult {
            daily,
            ..UsageSummaryResult::default()
        };
        let rollups = provider_rollups(&summary, Metric::Cost);
        assert_eq!(rollups.len(), SERIES_MAX);
        let other = rollups.iter().find(|r| r.name == "Other").unwrap();
        assert_eq!(other.cost, 3.0);
        let days = chart_totals(&summary, Metric::Tokens);
        assert_eq!(days.first().map(|d| d.0.as_str()), Some("2026-12-01"));
        assert_eq!(cost_text(1.5), "$1.50");
    }

    #[test]
    fn the_24h_chart_draws_the_hourly_points() {
        let point = |hour: &str, cost: f64| UsageHourlyPoint {
            hour_iso: hour.into(),
            provider: "anthropic".into(),
            total_tokens: 1,
            cost_usd: cost,
        };
        let summary = UsageSummaryResult {
            resolution: UsageResolution::Hour,
            hourly: vec![
                point("2026-12-16T10:00", 1.0),
                point("2026-12-16T09:00", 0.5),
                point("2026-12-16T10:00", 2.0),
            ],
            ..UsageSummaryResult::default()
        };
        assert_eq!(
            chart_totals(&summary, Metric::Cost),
            vec![("09:00".to_owned(), 0.5), ("10:00".to_owned(), 3.0)]
        );
        assert!(WINDOWS.iter().any(|(w, _)| *w == UsageWindow::All));
    }
}
