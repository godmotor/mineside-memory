"""Audit the L2 draft and produce offline Heart fixtures from pinned WordNets.

Draft rows are not an import manifest. This script does not extract senses,
write ontology edges, or classify a raw string.
"""
from collections import Counter, defaultdict, deque
from contextlib import ExitStack
from pathlib import Path
from xml.etree.ElementTree import iterparse
import argparse
import csv
import gzip
import hashlib
import json
import re
import tarfile
from typing import Any

DRAFT = Path(__file__).with_name('euler_taxonomy_l2_draft.tsv')
HASHES = {
    'zh': '39185ae607d7c955cadb7f0dcb51876bbf1282d509cdab231c5f1d1a0a7d8114',
    'ja': 'e6f141db243a78c729f5ef29a0dd2bdf434087dae170ad49b01034f19d9ff584',
    'en': '31f4af16c54b532fd5484d4cc33aee588a31bb5b70683ae8197842fde5b586bc',
}
COUNTS = {'noun': 10, 'verb': 10, 'adjective': 7, 'adverb': 6, 'auxiliary': 5}
TAGS = {'noun': 'n', 'verb': 'v'}
COLUMNS = ('class_id level parent_id kind zh_label ja_label en_label zh_cedict_line '
           'ja_synset en_synset criterion_zh positive_example_zh boundary_example_zh').split()
POS_PREFIX = {'adjective': 'adj', 'adverb': 'adv', 'auxiliary': 'aux'}
LEXICONS = {'en': ('oewn', '2025+'), 'ja': ('wnja', '2.1')}
REPLAY_WORDS = {
    'bat_animal': ('bat', 'oewn-02141851-n'), 'bat_tool': ('bat', 'oewn-02809564-n'),
    'home_place': ('home', 'oewn-08577045-n'), 'home_group': ('home', 'oewn-08094856-n'),
    'dog': ('dog', 'oewn-02086723-n'), 'domestic': ('domestic animal', 'oewn-01320032-n'),
    'canid': ('canid', 'oewn-02085998-n'), 'condition': ('condition', 'oewn-13943868-n'),
    'state': ('state', 'oewn-00024900-n'), 'meeting': ('meeting', 'oewn-08327319-n'),
    'sip': ('sip', 'oewn-01172967-v'), 'drink': ('drink', 'oewn-01172332-v'),
    'drink_alcohol': ('drink', 'oewn-01173463-v'),
}


def parse_table():
    with DRAFT.open(encoding='utf-8', newline='') as f:
        reader = csv.DictReader(f, delimiter='\t', strict=True)
        assert reader.fieldnames == COLUMNS
        rows = list(reader)
    assert len({r['class_id'] for r in rows}) == len(rows)
    assert Counter(r['parent_id'] for r in rows) == {'pos:' + p: n for p, n in COUNTS.items()}
    for row in rows:
        assert None not in row and all(x is not None for x in row.values()), row
        pos = row['parent_id'].split(':')[1]
        assert row['level'] == '2' and row['class_id'].startswith(f'l2:{POS_PREFIX.get(pos, pos)}:')
        assert all(row[k].strip() for k in COLUMNS[-3:]), row
        assert row['kind'] == ('is_a_candidate' if pos in TAGS else 'facet')
        assert bool(row['ja_synset']) == bool(row['en_synset']) == (pos in TAGS), row
    # One source headword in each language. Any uniqueness check is POS-local.
    for lang in HASHES:
        names = [(r['parent_id'], r[f'{lang}_label']) for r in rows]
        assert len(set(names)) == len(names)
        rule = r'[A-Za-z]+' if lang == 'en' else r'[^\W\d_]+'
        assert all(re.fullmatch(rule, name) for _, name in names)
    return rows


def scan_wordnet(file, lang, wanted):
    members, parents, nodes, lexicons = defaultdict(set), {}, {}, []
    with ExitStack() as stack:
        if lang == 'en':
            stream = stack.enter_context(gzip.open(file, 'rb'))
        else:
            tar = stack.enter_context(tarfile.open(file, 'r:xz'))
            xml = tar.extractfile('wnja/wnja-2.1.xml')
            assert xml is not None, 'Wn-Ja XML must be a regular archive member'
            stream = stack.enter_context(xml)
        for _, elem in iterparse(stream, events=('end',)):
            if elem.tag == 'LexicalEntry':
                lemma = elem.find('Lemma')
                name, pos = lemma.get('writtenForm'), lemma.get('partOfSpeech')
                if name in wanted:
                    members[name].update((pos, s.get('synset')) for s in elem.findall('Sense'))
                elem.clear()
            elif elem.tag == 'Synset':
                sid = elem.get('id')
                nodes[sid] = (elem.get('partOfSpeech'), elem.get('ili'))
                parents[sid] = {r.get('target') for r in elem.findall('SynsetRelation')
                                if r.get('relType') == 'hypernym'}
                elem.clear()
            elif elem.tag == 'Lexicon':
                lexicons.append((elem.get('id'), elem.get('version'), elem.get('language')))
    assert lexicons == [(*LEXICONS[lang], lang)], lexicons
    same_pos = {sid: tuple(sorted(t for t in links if nodes[t][0] == nodes[sid][0]))
                for sid, links in parents.items()}
    return members, same_pos, nodes, sum(map(len, parents.values()))


def shortest(graph, start: str, dest: str) -> list[str]:
    frontier: deque[tuple[str, ...]] = deque([(start,)])
    seen = {start}
    while frontier:
        path = frontier.popleft()
        if path[-1] == dest:
            return list(path)
        for parent in graph.get(path[-1], ()):
            if parent not in seen:
                seen.add(parent)
                frontier.append((*path, parent))
    return []


def report_coverage(graph, nodes, draft_anchors, lang):
    children = defaultdict(list)
    for sid, parents in graph.items():
        for parent in parents:
            children[parent].append(sid)
    for pos, pos_tag in TAGS.items():
        anchors = [r[f'{lang}_synset'] for r in draft_anchors if r['parent_id'] == f'pos:{pos}']
        hits: Counter[str] = Counter()
        for anchor in anchors:
            frontier, seen = [anchor], {anchor}
            while frontier:
                for child in children[frontier.pop()]:
                    if child not in seen:
                        seen.add(child)
                        frontier.append(child)
            hits.update(seen)
        # Include anchors themselves, but not instance_hypernym or inferred translations.
        fanout = Counter(hits[sid] for sid, (tag, _) in nodes.items() if tag == pos_tag)
        many = sum(n for degree, n in fanout.items() if degree > 1)
        print(f'{lang} {pos} synsets: total={sum(fanout.values())}, zero={fanout[0]}, '
              f'one={fanout[1]}, multiple={many}')


def check_sources(files, rows):
    for lang, f in files.items():
        assert hashlib.sha256(f.read_bytes()).hexdigest() == HASHES[lang], (lang, f)
    line_index = {int(r['zh_cedict_line']): r['zh_label'] for r in rows}
    assert len(line_index) == len(rows)
    with gzip.open(files['zh'], 'rt', encoding='utf-8') as f:
        actual = {i: s.split()[1] for i, s in enumerate(f, 1) if i in line_index}
    assert actual == line_index
    print(f'zh: {len(actual)}/{len(rows)} headword references verified (not sense/POS verification)')

    wordnets = {}
    draft_anchors = [r for r in rows if r['kind'] == 'is_a_candidate']
    for lang in ('ja', 'en'):
        label = f'{lang}_label'
        wanted = {r[label] for r in rows}
        if lang == 'en':
            wanted.update(word for word, _ in REPLAY_WORDS.values())
            wanted.add('work')
        members, graph, nodes, raw_edges = scan_wordnet(files[lang], lang, wanted)
        assert all(members[r[label]] for r in rows)
        for row in draft_anchors:
            assert (TAGS[row['parent_id'][4:]], row[f'{lang}_synset']) in members[row[label]], row
        nested = []
        for pos in TAGS:
            ids = [r[f'{lang}_synset'] for r in draft_anchors if r['parent_id'] == f'pos:{pos}']
            assert len(ids) == len(set(ids)), (lang, pos, 'duplicate synset anchors')
            nested.extend(p for a in ids for b in ids if a != b and (p := shortest(graph, a, b)))
        assert not nested, (lang, nested)
        ids = {r[f'{lang}_synset'] for r in draft_anchors}
        touched = {p for edges in graph.values() for p in edges if p in ids}
        print(f'{lang}: {len(rows)}/{len(rows)} headwords; {len(ids)} POS-bound anchors; '
              f'{len(nested)} nested anchor pairs in available paths; '
              f'{sum(map(len, graph.values()))}/{raw_edges} explicit hypernyms same-POS; '
              f'{len(touched)}/{len(ids)} anchors with explicit children')
        report_coverage(graph, nodes, draft_anchors, lang)
        wordnets[lang] = (members, graph, {sid: ili for sid, (_, ili) in nodes.items()})
    alignment_pairs = [(wordnets['ja'][2][r['ja_synset']], wordnets['en'][2][r['en_synset']])
                       for r in draft_anchors]
    assert all(ja and ja == en for ja, en in alignment_pairs), alignment_pairs
    print(f'ja/en: {len(alignment_pairs)} shared ILI anchors (alignment references only, not graph edges)')
    return wordnets['en'][:2]


def make_cases(rows, members, graph):
    ids = {r['class_id'].rsplit(':', 1)[1]: r['en_synset'] for r in rows if r['en_synset']}
    for key, (word, synset) in REPLAY_WORDS.items():
        assert (synset[-1], synset) in members[word], (word, synset)
        ids[key] = synset
    assert {('v', ids['operate']), ('v', ids['labor'])} <= members['work']
    assert ids['operate'] != ids['labor']
    for parent in ('domestic', 'canid'):
        assert ids[parent] in graph[ids['dog']]
    assert not shortest(graph, ids['bat_tool'], ids['organism'])  # no evidence, not a negative premise

    rule = dict(rule_id='strict-taxonomic-is-a/1', relation_id='is_a', direction='narrower_to_broader',
                transitive=True, asymmetric=True)
    edge_fields = {k: rule[k] for k in ('relation_id', 'direction')}
    scopes = {pos: dict(profile_id='word-network', account_id='oewn-2025+',
                        conversation_id=f'en:{pos}:l2-review-v1') for pos in ('n', 'v')}

    def record(a, b, *, name=None, counterfactual=None, polarity='positive', status='verified') -> dict[str, Any]:
        assert a[-1] == b[-1]
        if counterfactual is None:
            assert b in graph[a], (a, b)
        return dict(record_id=name or f'{a}->{b}', scope=scopes[a[-1]], status=status,
                    valid_from_utc_ms=0, valid_to_utc_ms=None,
                    conclusion=dict(**edge_fields, from_id=a, to_id=b, polarity=polarity,
                                    evidence_refs=[counterfactual or f'OpenEnglishWordNet2025+:{a}/hypernym/{b}']))

    def proof(start, dest, via=None):
        start, dest = ids[start], ids[dest]
        seq = shortest(graph, ids[via] if via else start, dest)
        assert seq, (start, dest, via)
        if via:
            seq.insert(0, start)
        assert len(seq) >= 3
        return seq, [record(x, y) for x, y in zip(seq, seq[1:])]

    def case(name, start, dest, records, **checks):
        a, b = ids[start], ids[dest]
        assert a[-1] == b[-1]
        return dict(case_id=name, mode='relation', input=dict(scope=scopes[a[-1]], as_of_utc_ms=1,
                    query=dict(**edge_fields, from_id=a, to_id=b), records=records, relation_rules=[rule]),
                    expect=[dict(path=k, equals=v) for k, v in checks.items()])

    def derived(name, start, dest, seq, records, all_records=None):
        return case(name, start, dest, records if all_records is None else all_records, **{
            '/status': 'derived', '/entity_path': seq, '/claim/from_id': ids[start], '/claim/to_id': ids[dest],
            '/premise_record_ids': [r['record_id'] for r in records],
            '/evidence_refs': [r['conclusion']['evidence_refs'] for r in records]})

    bat, bat_records = proof('bat_animal', 'organism')
    place, place_records = proof('home_place', 'location')
    group, group_records = proof('home_group', 'group')
    dog_short, short_records = proof('dog', 'organism', 'domestic')
    dog_long, long_records = proof('dog', 'organism', 'canid')
    dog_all = list({r['record_id']: r for r in short_records + long_records}.values())
    state, state_records = proof('condition', 'attribute', 'state')
    meet_e, meet_e_records = proof('meeting', 'event')
    meet_g, meet_g_records = proof('meeting', 'group')
    meet_all = list({r['record_id']: r for r in meet_e_records + meet_g_records}.values())
    sip, sip_records = proof('sip', 'ingest', 'drink')
    assert len(sip_records) == 2
    mismatched = record(ids['drink_alcohol'], ids['ingest'])
    a, b = ids['bat_animal'], ids['organism']
    denial = record(a, b, name='test-denial', counterfactual='test:counterfactual-denial', polarity='negative')
    reverse = record(b, a, name='test-reverse', counterfactual='test:counterfactual-cycle')
    outside = {**bat_records[0], 'scope': {**scopes['n'], 'conversation_id': 'different-snapshot'}}
    non_taxonomic = {**sip_records[1], 'conclusion': {**sip_records[1]['conclusion'],
                     'relation_id': 'related', 'evidence_refs': ['test:counterfactual-association']}}
    no_proof = {'/status': 'unresolved', '/reason': 'no_verified_path', '/claim': None}
    cases = [
        derived('bat-animal-to-organism', 'bat_animal', 'organism', bat, bat_records),
        case('bat-tool-wrong-id', 'bat_tool', 'organism', bat_records, **no_proof),
        derived('home-dwelling-to-location', 'home_place', 'location', place, place_records),
        derived('home-household-to-group', 'home_group', 'group', group, group_records),
        case('different-snapshot', 'bat_animal', 'organism', [outside, *bat_records[1:]], **no_proof),
        case('contradiction-not-a-vote', 'bat_animal', 'organism', [*bat_records, denial], **{
            '/status': 'conflict', '/claim': None, '/conflicts/0/kind': 'polarity_conflict',
            '/conflicts/0/premise_record_ids': [r['record_id'] for r in bat_records] + ['test-denial']}),
        derived('after-external-review', 'bat_animal', 'organism', bat, bat_records,
                [*bat_records, dict(denial, status='rejected')]),
        case('strict-cycle', 'bat_animal', 'organism', [*bat_records, reverse], **{
            '/status': 'conflict', '/claim': None, '/conflicts/0/kind': 'strict_cycle'}),
        derived('dog-two-parents-both-present', 'dog', 'organism', dog_short, short_records, dog_all),
        derived('dog-alternate-parent-path', 'dog', 'organism', dog_long, long_records),
        derived('state-belongs-under-attribute', 'condition', 'attribute', state, state_records),
        derived('meeting-source-path-to-event', 'meeting', 'event', meet_e, meet_e_records, meet_all),
        derived('meeting-source-path-to-group', 'meeting', 'group', meet_g, meet_g_records, meet_all),
        derived('sip-through-drink-to-ingest', 'sip', 'ingest', sip, sip_records),
        case('drink-same-label-wrong-middle', 'sip', 'ingest', [sip_records[0], mismatched], **no_proof),
        case('association-does-not-close-taxonomy', 'sip', 'ingest', [sip_records[0], non_taxonomic], **no_proof),
    ]
    return cases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for lang in HASHES:
        parser.add_argument(f'--{lang}', type=Path, required=True, help='Local pinned dictionary archive')
    parser.add_argument('--out', type=Path, required=True, help='New replay JSON file; refuses overwrite')
    args = parser.parse_args()
    if not __debug__:
        parser.error('Run without -O so audit assertions are enabled')
    rows = parse_table()
    members, graph = check_sources({lang: getattr(args, lang) for lang in HASHES}, rows)
    cases = make_cases(rows, members, graph)
    with args.out.open('x', encoding='utf-8', newline='\n') as f:
        json.dump(dict(schema_version='selen-heart-replay/1', cases=cases), f, ensure_ascii=False, indent=2)
        f.write('\n')
    print(f'L2 draft: {len(rows)} rows; {COUNTS}; {len(cases)} fixtures written to {args.out}')


if __name__ == '__main__':
    main()
