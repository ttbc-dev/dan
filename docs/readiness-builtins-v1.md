# Readiness built-in rules v1

This document freezes the v1 contract for Dan's built-in readiness rules.
Every rule runs through the mandatory readiness engine (`lib/dan/readiness/engine.rb`):
applicability is evaluated separately, every configured rule is mandatory, and
the rule returns one value of the closed algebra `PASS`, `FAIL`, `UNKNOWN` or
`SKIP`. Built-in rules are pure functions over normalized `Issue` values; they
perform no I/O, read no clock or environment, and never mutate issue text or
configuration.

`PASS` is a structural statement about the observed issue text. It never claims
that the underlying decision, acceptance criteria or implementation is
semantically correct.

## Rule parameter contracts

The rule id and version are fixed by `Dan::Readiness::BUILTIN_RULES`:

| Rule id (version 1) | Required params | Optional params |
| --- | --- | --- |
| `builtin/required_section` | `section` (string) | none |
| `builtin/non_empty_section` | `section` (string) | none |
| `builtin/required_label` | `label` (string) | none |
| `builtin/checklist_resolved` | none | `section` (string) |
| `builtin/decisions_resolved` | `section` (string), `allow_missing` (boolean), `require_rationale` (boolean) | none |

`section` reuses the `dan.config/v1#/$defs/sectionName` grammar: one non-empty
control-free line of at most 1024 characters. `label` reuses the
`dan.snapshot/v1#/$defs/label` grammar: one non-empty control-free string of at
most 256 characters. The configuration loader rejects values that violate these
grammars with the `rule param violates constraint` violation. A direct engine
call with malformed params fails closed as `UNKNOWN` with reason
`invalid_rule_config` and evidence `{"param": "<name>"}`.

## Missing inputs

Normalized issue facts are nullable: `nil` means the fact was not observed, not
empty. When a rule needs an unobserved fact it returns `UNKNOWN` with reason
`missing_input` and bounded evidence `{"missing_inputs": ["body"]}` or
`{"missing_inputs": ["labels"]}`. An observed empty body or empty label list is
data and produces a definite `FAIL`, not `UNKNOWN`.

## Bounded Markdown interpretation

Issue bodies are treated as data. The v1 rules interpret only this bounded
Markdown subset:

- **ATX headings only**: up to three leading spaces, one to six `#` characters,
  at least one space or tab, then the title; an optional closing sequence of
  `#` characters preceded by whitespace is stripped. Heading titles are trimmed
  and compared case-insensitively; internal whitespace is not normalized. A
  title that cannot be compared case-insensitively is treated as not matching.
  Setext headings and indented code headings are outside the subset.
- **Section boundaries**: a section starts after its heading and ends at the
  next heading of the same or a higher level. Nested lower-level headings stay
  inside the section but are not content for decision/checklist parsing. If the
  same title appears more than once, every matching section is included so a
  later duplicate cannot hide unresolved content.
- **Fenced code blocks**: three or more backticks or tildes with up to three
  leading spaces open a fence; a matching fence of the same character and at
  least the opening length closes it. Backtick fences whose info string
  contains a backtick do not open. Fenced content is excluded from heading,
  checklist and decision parsing; an unclosed fence extends to the end of the
  body.
- **HTML comment blocks**: a line beginning with an HTML comment (up to three
  leading spaces) opens a comment block that ends at the first `-->` or at the
  end of the body. Comment block lines are blank for structural parsing,
  including text after the closing marker on the same line; a trailing `<!--`
  after that closing marker is an inline opener and never reopens a block. Empty
  comments `<!-->` and `<!--->` count as complete on the same line. A `<!--`
  that starts after other text is stripped only when it closes on the same
  line; an unclosed inline opener stays literal text and never hides following
  lines. Comments inside a fenced block are literal code content.
- **Task list items**: up to three leading spaces, a list marker (`-`, `+`,
  `*` or an ordered marker `1.` / `1)`), whitespace, then `[ ]`, `[x]` or `[X]`
  followed by whitespace or end of line. Four-space-indented lines are code and
  are ignored. Non-task bullets and malformed checkboxes are not task items.
- **Decision items**: single-line list items inside the decisions section.
  Lines are not joined; a multi-line rationale is outside the subset.

Everything outside this subset is literal text and is never executed. Parsing
is linear in the body length: closing heading hashes, em-dash annotations and
rationale separators are scanned without unbounded regex backtracking, so long
whitespace runs cannot consume quadratic time.

## Rule semantics, reason codes and evidence

Evidence objects are bounded (`dan.rule/v1#/$defs/evidence`): flat scalar or
scalar-array values, at most 16 properties and 4096 bytes. Line numbers are
1-based original body line numbers. Lists of line numbers are capped at 16
entries; counts are retained in separate integer fields. Section names echoed
in evidence are UTF-8-safely truncated to at most 3072 bytes so a maximum-length
multibyte section param still fits the evidence bound; the full value remains in
the rule configuration.

### `builtin/required_section`

Passes when at least one matching section heading exists, even if its body is
empty.

- PASS `section_present`: `{"section": <name>, "section_count": <n>}`
- FAIL `section_missing`: `{"section": <name>, "section_count": 0}`

### `builtin/non_empty_section`

Passes when a matching section exists and contains content beyond blank lines,
HTML comments and heading lines. Fenced content and fence markers count as
content.

- PASS `section_non_empty`: `{"section": <name>, "section_count": <n>, "content_lines": <n>}`
- FAIL `section_missing`: `{"section": <name>, "section_count": 0, "content_lines": 0}`
- FAIL `section_empty`: `{"section": <name>, "section_count": <n>, "content_lines": 0}`

### `builtin/required_label`

Compares normalized label strings exactly; no case folding or prefix matching.

- PASS `label_present`: `{"label": <label>}`
- FAIL `label_missing`: `{"label": <label>}`
- UNKNOWN `missing_input`: `{"missing_inputs": ["labels"]}` when labels are unobserved

### `builtin/checklist_resolved`

With `section`, parses task items in every matching section and fails with
`section_missing` when no matching section exists. Without `section`, parses
task items across the whole body (`"scope": "body"`). Code fences and comments
are ignored. If no task item exists, the rule fails closed with
`checklist_missing`; it passes only when at least one task item exists and all
are checked.

- PASS `checklist_complete`: base evidence plus `checked_items`, `unchecked_items: 0`, `unchecked_lines: []`
- FAIL `checklist_unresolved`: base evidence plus `checked_items`, `unchecked_items`, `unchecked_lines`
- FAIL `checklist_missing`: base evidence plus zero counts
- FAIL `section_missing`: `{"section": <name>, "section_count": 0, "checked_items": 0, "unchecked_items": 0, "unchecked_lines": []}`

### `builtin/decisions_resolved`

Parses decision entries in every matching section. If the section is absent,
`allow_missing: true` yields PASS `section_missing_allowed`; `allow_missing:
false` yields FAIL `section_missing`. A present section with only blank lines,
comments, heading lines or an exact case-insensitive `None` / `None.` marker
(the whole trimmed line, with no additional prose) has no decisions and passes
with `no_decisions_required`.

Every other non-blank content line is a decision entry. Plain prose is
unresolved (`not_checklist_item`); a bullet without a checkbox is unresolved
(`missing_checkbox`); an unchecked task item is unresolved (`unchecked`). A
checked task item must have a single-line annotation separated from the
decision title by an em dash (`—`): `- [x] <decision> — <chosen option>`.
When `require_rationale` is true, the annotation must also split the chosen
option from the rationale at the first period followed by whitespace:
`- [x] <decision> — <chosen option>. <rationale>`. A missing annotation or empty
chosen option is unresolved (`missing_chosen_option`); a missing rationale is
unresolved (`missing_rationale`).

- PASS `decisions_complete`: `{"section": <name>, "section_count": <n>, "decisions": <n>, "resolved": <n>, "unresolved": 0, "unresolved_lines": [], "unresolved_kinds": []}`
- PASS `no_decisions_required`: same shape with `decisions: 0`
- PASS `section_missing_allowed`: `{"section": <name>, "section_count": 0, "allow_missing": true}`
- FAIL `section_missing`: `{"section": <name>, "section_count": 0, "allow_missing": false}`
- FAIL `decisions_unresolved`: same shape as `decisions_complete` with non-zero `unresolved`, capped `unresolved_lines`, and sorted distinct `unresolved_kinds`

A checked box or format marker is evidence of a recorded decision only; it
does not establish that the chosen option is correct or well justified.

## Configuration examples for differing issue conventions

The same rules adapt to different heading conventions by changing `params`,
not by changing the parser. For example, a repository using a Definition of
Done and Design decisions convention can configure:

```yaml
readiness:
  allow_empty: false
  rules:
    - type: builtin/required_section
      version: 1
      params:
        section: Definition of Done
      when: ~
    - type: builtin/non_empty_section
      version: 1
      params:
        section: Problem
      when: ~
    - type: builtin/required_label
      version: 1
      params:
        label: type:feature
      when: ~
    - type: builtin/checklist_resolved
      version: 1
      params:
        section: Definition of Done
      when: ~
    - type: builtin/decisions_resolved
      version: 1
      params:
        section: Design decisions
        allow_missing: true
        require_rationale: true
      when:
        label: type:feature
```

A bug-oriented convention can instead require `Steps to Reproduce` with
`builtin/non_empty_section` under `when: {label: type:bug}` and put
`checklist_resolved` on `Acceptance Criteria`. The executable example in
`docs/dan.config.example.yaml` exercises all five built-in rules.
