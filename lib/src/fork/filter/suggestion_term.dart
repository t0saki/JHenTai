typedef SuggestionTerm = ({int start, String? operator, String text});

/// Finds the term being typed at the end of [keyword], to ask EHentai for suggestions.
///
/// It is the last word, except that everything after an operator belongs to one term, e.g. "-big bre": taking only "bre" would lose the
/// operator, and turn an exclusion into an inclusion once the suggestion is tapped. A closed quote ends such a term.
SuggestionTerm findSuggestionTerm(String keyword) {
  int start = keyword.lastIndexOf(' ') + 1;

  RegExpMatch? operatorTerm = RegExp(r'(?<=^|\s)[-~](?!.*\s[-~])[^"]*(?:"[^"]*"?)?$').firstMatch(keyword);
  if (operatorTerm != null) {
    start = operatorTerm.start;
  }

  String term = keyword.substring(start);
  if (term.startsWith('-') || term.startsWith('~')) {
    return (start: start, operator: term[0], text: term.substring(1).replaceAll('"', '').trim());
  }
  return (start: start, operator: null, text: term);
}
