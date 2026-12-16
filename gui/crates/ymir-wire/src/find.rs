//! Find in the timeline: the matches of a query in the texts of the rows. ASCII letters match
//! either case. Pure: no I/O.

use std::ops::Range;

/// One match: the row it is in and its byte range in the text of that row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hit {
    pub row: String,
    pub range: Range<usize>,
}

/// The byte ranges of `query` in `text`, without overlap; an empty query matches nothing.
pub fn ranges(text: &str, query: &str) -> Vec<Range<usize>> {
    if query.is_empty() {
        return Vec::new();
    }
    // ASCII case folding keeps every byte offset, so the ranges are valid in `text`.
    let hay = text.to_ascii_lowercase();
    let needle = query.to_ascii_lowercase();
    hay.match_indices(needle.as_str())
        .map(|(at, _)| at..at + needle.len())
        .collect()
}

/// The matches of `query` in `rows` (a row id and its text), in row order.
pub fn hits<'a>(rows: impl IntoIterator<Item = (&'a str, &'a str)>, query: &str) -> Vec<Hit> {
    rows.into_iter()
        .flat_map(|(row, text)| {
            ranges(text, query).into_iter().map(move |range| Hit {
                row: row.to_owned(),
                range,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_matches_ignore_the_case_and_do_not_overlap() {
        assert_eq!(ranges("Aaa aA", "aa"), vec![0..2, 4..6]);
        assert!(ranges("text", "").is_empty());
        assert_eq!(ranges("é Rust", "rust"), vec![3..7]);
    }

    #[test]
    fn the_hits_keep_the_row_order() {
        let rows = [("i1", "find the bug"), ("i2", "no"), ("i3", "Find, find")];
        let hits = hits(rows, "find");
        let found: Vec<(&str, usize)> = hits
            .iter()
            .map(|h| (h.row.as_str(), h.range.start))
            .collect();
        assert_eq!(found, vec![("i1", 0), ("i3", 0), ("i3", 6)]);
    }
}
