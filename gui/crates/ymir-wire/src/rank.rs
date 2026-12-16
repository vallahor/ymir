//! Fuzzy matching and ranking for the command palette and the quick switcher, with the
//! semantics of `ui/app/palette.zig` (`fuzzy_match`, `match_score`) and
//! `ui/app/quick_switcher.zig` (`best_score_2`, `item_greater`).

/// The label bytes that count against a match's score.
const LABEL_SCORED_BYTES_MAX: usize = 1024;

/// The bonus of a hit on an item's first field in the quick switcher.
pub const FIRST_FIELD_BONUS: i32 = 16;

/// Where the filter sits in a label.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MatchKind {
    /// The label starts with the filter.
    Prefix,
    /// The label holds the filter at the start of a word (after `/ _ - . :` or a space).
    WordStart,
    /// The label holds the filter inside a word.
    Substring,
    /// The label holds the filter's characters in order, with gaps.
    Subsequence,
}

/// A run of matched label bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    pub start: usize,
    pub len: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Match {
    pub kind: MatchKind,
    /// The matched bytes of the label, in order; adjacent runs are one.
    pub runs: Vec<Span>,
}

/// A word starts at `at`: the label's start, or after `/ _ - . :` or a space.
fn word_start(label: &str, at: usize) -> bool {
    at == 0
        || matches!(
            label.as_bytes()[at - 1],
            b'/' | b'_' | b'-' | b'.' | b':' | b' '
        )
}

/// The first place at or after `from` where `haystack` holds `needle`, ASCII case folded.
fn find_folded(haystack: &str, needle: &str, from: usize) -> Option<usize> {
    let (h, n) = (haystack.as_bytes(), needle.as_bytes());
    if n.is_empty() || from > h.len() || n.len() > h.len() - from {
        return None;
    }
    (from..=h.len() - n.len()).find(|&at| h[at..at + n.len()].eq_ignore_ascii_case(n))
}

/// The codepoints of `text`, each as its bytes.
fn pieces(text: &str) -> impl Iterator<Item = &str> {
    text.char_indices()
        .map(|(at, ch)| &text[at..at + ch.len_utf8()])
}

/// How `needle` matches `label`, ASCII letters of either case equal; `None`: no match.
pub fn fuzzy_match(label: &str, needle: &str) -> Option<Match> {
    if needle.is_empty() {
        return Some(Match {
            kind: MatchKind::Prefix,
            runs: Vec::new(),
        });
    }
    if let Some(first) = find_folded(label, needle, 0) {
        // A later place at a word start matches better than the first inside a word.
        let mut start = first;
        if !word_start(label, first) {
            let mut from = first + 1;
            while let Some(later) = find_folded(label, needle, from) {
                if word_start(label, later) {
                    start = later;
                    break;
                }
                from = later + 1;
            }
        }
        let kind = if start == 0 {
            MatchKind::Prefix
        } else if word_start(label, start) {
            MatchKind::WordStart
        } else {
            MatchKind::Substring
        };
        return Some(Match {
            kind,
            runs: vec![Span {
                start,
                len: needle.len(),
            }],
        });
    }
    // For paths, match inside the basename when the whole needle fits there.
    let mut start_at = 0;
    if let Some(slash) = label.rfind('/') {
        let base = slash + 1;
        let mut probe = base;
        let fits = pieces(needle).all(|piece| match find_folded(label, piece, probe) {
            Some(hit) => {
                probe = hit + piece.len();
                true
            }
            None => false,
        });
        if fits {
            start_at = base;
        }
    }
    let mut runs: Vec<Span> = Vec::new();
    let mut at = start_at;
    for piece in pieces(needle) {
        let start = find_folded(label, piece, at)?;
        match runs.last_mut() {
            Some(last) if last.start + last.len == start => last.len += piece.len(),
            _ => runs.push(Span {
                start,
                len: piece.len(),
            }),
        }
        at = start + piece.len();
    }
    Some(Match {
        kind: MatchKind::Subsequence,
        runs,
    })
}

/// How well `found` matches `label`, the higher the better (`palette.zig` `match_score`).
pub fn match_score(label: &str, found: &Match) -> i32 {
    if found.runs.is_empty() {
        return 0;
    }
    let length_cost = i32::try_from(label.len().min(LABEL_SCORED_BYTES_MAX) / 4).unwrap_or(0);
    let place = match found.kind {
        MatchKind::Prefix => 60,
        MatchKind::WordStart => 40,
        MatchKind::Substring => 0,
        MatchKind::Subsequence => {
            let mut score: i32 = 20;
            for (index, run) in found.runs.iter().enumerate() {
                if word_start(label, run.start) {
                    score += 12;
                }
                let text = label.get(run.start..run.start + run.len).unwrap_or("");
                let codepoints = i32::try_from(text.chars().count()).unwrap_or(1);
                score += 10 * (codepoints - 1);
                if index > 0 {
                    let before = found.runs[index - 1];
                    let gap = run.start - (before.start + before.len);
                    score -= i32::try_from(gap.min(20)).unwrap_or(20);
                }
            }
            return score - length_cost;
        }
    };
    let matched = i32::try_from(found.runs[0].len).unwrap_or(0);
    100 + 8 * matched + place - length_cost
}

/// The score of `needle` in `label`, or `None` when it does not match.
pub fn score(label: &str, needle: &str) -> Option<i32> {
    fuzzy_match(label, needle).map(|found| match_score(label, &found))
}

/// The best score over an item's fields; a hit on the first field gains `FIRST_FIELD_BONUS`.
pub fn best_score(fields: &[&str], needle: &str) -> Option<i32> {
    fields
        .iter()
        .enumerate()
        .filter_map(|(index, field)| {
            let bonus = if index == 0 { FIRST_FIELD_BONUS } else { 0 };
            score(field, needle).map(|s| s + bonus)
        })
        .max()
}

/// The indices of `items` that match `needle`, best first; equal scores keep the list order.
pub fn ranked<T>(
    items: &[T],
    needle: &str,
    score_of: impl Fn(&T, &str) -> Option<i32>,
) -> Vec<usize> {
    let mut kept: Vec<(usize, i32)> = items
        .iter()
        .enumerate()
        .filter_map(|(i, item)| score_of(item, needle).map(|s| (i, s)))
        .collect();
    kept.sort_by_key(|&(_, score)| std::cmp::Reverse(score));
    kept.into_iter().map(|(i, _)| i).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_match_kinds_follow_the_place_of_the_filter() {
        assert_eq!(
            fuzzy_match("settings", "set").unwrap().kind,
            MatchKind::Prefix
        );
        assert_eq!(
            fuzzy_match("open settings", "set").unwrap().kind,
            MatchKind::WordStart
        );
        assert_eq!(
            fuzzy_match("reset", "set").unwrap().kind,
            MatchKind::Substring
        );
        assert_eq!(
            fuzzy_match("s-e-t", "set").unwrap().kind,
            MatchKind::Subsequence
        );
        assert!(fuzzy_match("theme", "xyz").is_none());
    }

    #[test]
    fn a_later_word_start_beats_the_first_place_inside_a_word() {
        let found = fuzzy_match("reset settings", "set").unwrap();
        assert_eq!(found.kind, MatchKind::WordStart);
        assert_eq!(found.runs, vec![Span { start: 6, len: 3 }]);
    }

    #[test]
    fn a_prefix_beats_a_word_start_which_beats_a_gap() {
        let prefix = score("theme", "th").unwrap();
        let word = score("my theme", "th").unwrap();
        let inside = score("bathe", "th").unwrap();
        let gaps = score("t-h", "th").unwrap();
        assert!(prefix > word && word > inside && inside > gaps);
    }

    #[test]
    fn a_path_matches_inside_its_basename_first() {
        let found = fuzzy_match("src/lib.rs", "lr").unwrap();
        assert_eq!(found.runs[0].start, 4);
    }

    #[test]
    fn the_first_field_gains_and_ranking_is_stable() {
        let items = [
            ("alpha", "s1"),
            ("beta", "alpha"),
            ("alphabet", "s3"),
            ("gamma", "s4"),
        ];
        let order = ranked(&items, "alpha", |item, needle| {
            best_score(&[item.0, item.1], needle)
        });
        assert_eq!(order, vec![0, 2, 1]);
        assert_eq!(
            ranked(&items, "", |item, needle| best_score(&[item.0], needle)),
            vec![0, 1, 2, 3]
        );
    }
}
