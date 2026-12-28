"""Offline strict Feed: pinned subprocess, disposable store, synthetic publisher."""
import json
from pathlib import Path
import unittest
from unittest.mock import patch

from host.personalization import test_publisher_feeds as fixtures
from host.personalization import generation as gen
from host.personalization import generation_pipeline as pipe
from host.personalization import generation_runtime as rt

TITLE = "Shared state faces stricter Swift checks"
BODY = ("Developers testing the beta now need to revisit how their projects share state. "
        "Apple's migration guidance identifies which sections need updating.")
TITLE_2 = "Smaller app releases can reach customers sooner"
BODY_2 = ("Developers making minor revisions spend less time waiting for approval. "
          "More of those submissions now qualify for faster handling.")
PRIVATE = "Private sandbox rehearsal begins after Monday's meeting."

WRITER = '''
import json, sys
request = json.load(sys.stdin)
assert set(request) == {'protocol', 'recipe', 'instructions', 'output_language',
                        'max_items', 'max_output_tokens', 'public_sources'}
assert request['recipe'] == 'feed-public' and request['output_language'] == 'en-GB'
assert request['max_items'] == %(count)r and request['max_output_tokens'] == 1800
sources = request['public_sources']
assert [s['source_index'] for s in sources] == list(range(len(sources)))
assert sorted((s['headline'], s['excerpt']) for s in sources) == %(sources)r
assert all(set(s) == {'source_index', 'headline', 'excerpt'} for s in sources)
indexes = {s['headline']: s['source_index'] for s in sources}
response = json.loads(%(response)r)
for item in response['items']:
    if item.get('source_index') in indexes:
        item['source_index'] = indexes[item['source_index']]
print(json.dumps(response))
'''


def brief(title=TITLE, body=BODY, index=0):
    return dict(title=title, body=body, source_index=index)


def counts(**changes):
    return dict(dict(abandoned=0, missing=0, wrong_language=0, duplicate_source=0,
                     invalid_source=0), **changes)



class StrictPublicFeedTests(unittest.TestCase):
    def setUp(self):
        self.site = fixtures.PublisherFeedTests()
        self.site.setUp()
        self.addCleanup(self.site.doCleanups)
        self.store = self.site.store

    def generate(self, response=None, *, slot='strict-slot', language='en-GB',
                 publisher=True, isolation=True, language_reads=None, articles=(fixtures.APPLE_1,),
                 max_items=8, topical=True):
        if publisher and topical:
            self.private_match()
        script = Path(self.site.script)
        if response is None:
            response = {'items': [brief()]}
        response.setdefault('counts', counts(missing=len(articles) - len(response['items'])))
        sources = sorted((article[0], article[2]) for article in articles)
        script.write_text(WRITER % dict(count=len(articles), sources=sources,
                                        response=json.dumps(response)))
        with self.store.host_operation(self.store.worker_scope()) as db:
            gen.register_runtime(db, self.store.current_scope(db), provider_id='apple-foundation',
                                 model_id='foundation', program_digests=[
                                     rt.program_digest(path)[0] for path in (self.site.python, str(script))],
                                 verify_local=lambda *_: True)
        wiring = (dict(grant=self.site.current_grant(self.site.grant['id']),
                       topics=('Apple development',), load=self.site.load) if publisher else None)
        with patch.object(pipe.feed_instructions, 'generation_language',
                          return_value=language, side_effect=language_reads):
            return pipe.run_surface(self.store, 'feed', slot,
                                    program_paths=[self.site.python, str(script)],
                                    verify_isolation=lambda runtime: isolation and (
                                        runtime['provider_id'], runtime['model_id']) == ('apple-foundation', 'foundation'),
                                    sandbox=fixtures.SANDBOX, max_items=max_items, edition_kind='morning',
                                    publisher=wiring, user_instructions='private standing marker')

    def private_match(self):
        note = self.site.vault / 'notes' / 'n1.md'
        note.write_text('# Swift concurrency\nI am migrating my Swift concurrency code. ' + PRIVATE
                        + '\n\n# App Store review\nI want to follow App Store review changes.\n')
        grant = self.site.current_grant(self.site.local_grant['id'])
        bound = pipe.bind_root(self.store, grant, str(self.site.vault), 'document',
                               admin_allowed=lambda *_: True, verify_local=lambda *_: True)
        pipe.collect_documents(self.store, grant, bound, 'notes', ('n1',),
                               resolve_path=lambda _: 'notes/n1.md')
        return grant

    def test_artifact_has_authored_copy_provenance_and_withdrawable_private_ref(self):
        grant = self.private_match()
        result = self.generate()
        self.assertEqual((result['outcome'], result['accepted'], result['model_attempts']),
                         ('published', 1, 1), result)
        post, = self.site.posts()
        self.assertEqual((post['title'], post['body'], post['artwork']), (TITLE, BODY, 'technology'))
        self.assertNotIn(fixtures.APPLE_1[0], post['why'])
        self.assertNotIn(PRIVATE, json.dumps(post))
        block, = post['blocks']
        self.assertEqual((block['title'], block['destination']), ('Apple Developer', fixtures.APPLE_1[1]))
        self.assertEqual(block['subtitle'], '2027-01-15')
        private, = [ref for ref in post['sources'] if ref['grant_id'] == grant['id']]
        expected = self.store.db.execute('SELECT id, revision FROM evidence_records WHERE grant_id=? '
                                         "AND state='current'", (grant['id'],)).fetchone()
        self.assertEqual((private['record_id'], private['revision']), tuple(expected))
        self.assertEqual(private['grant_revision'], grant['revision'])
        self.assertFalse(post['offline_display_allowed'])
        self.store.revoke_grant_verified(grant['id'], grant['revision'])
        self.assertEqual(self.site.posts(), [])

    def test_missing_language_does_not_run_legacy_writer(self):
        result = self.generate(language=None)
        self.assertEqual((result['outcome'], result['reason'], result['model_attempts']),
                         ('failed', 'feed_language_required', 0), result)
        self.assertEqual(self.site.posts(), [])

    def test_language_withdrawn_during_authoring_cannot_publish(self):
        result = self.generate(language_reads=['en-GB', None])
        self.assertEqual((result['outcome'], result['reason'], result['model_attempts']),
                         ('failed', 'publication_conflict', 1), result)
        self.assertEqual(self.site.posts(), [])

    def test_declined_public_copy_has_no_scraped_fallback(self):
        result = self.generate({'items': [], 'counts': counts(abandoned=1)})
        self.assertEqual((result['outcome'], result['model_attempts']), ('empty', 1), result)
        self.assertEqual(self.site.posts(), [])

    def test_rejects_verbatim_public_copy(self):
        result = self.generate({'items': [brief(fixtures.APPLE_1[0], fixtures.APPLE_1[2])]})
        self.assertEqual(result['reason'], 'output_rejected', result)
        self.assertEqual(self.site.posts(), [])

    def test_rejects_known_private_copy(self):
        self.private_match()
        result = self.generate({'items': [brief(body=BODY + ' ' + PRIVATE)]})
        self.assertEqual(result['reason'], 'output_rejected', result)
        self.assertEqual(self.site.posts(), [])

    def test_untrusted_writer_cannot_publish_publisher_copy(self):
        result = self.generate(isolation=False)
        self.assertEqual((result['outcome'], result['reason']), ('failed', 'local_isolation_unverified'), result)
        self.assertEqual(self.site.posts(), [])

    def test_title_only_or_authority_fields_are_rejected(self):
        for slot, item in [('title-only', {'title': TITLE, 'source_index': 0}),
                           ('forged-ref', dict(brief(), sources=[]))]:
            with self.subTest(slot=slot):
                result = self.generate({'items': [item]}, slot=slot)
                self.assertEqual(result['reason'], 'output_rejected', result)
                self.assertEqual(self.site.posts(), [])

    def test_previously_delivered_destination_never_reaches_writer(self):
        self.assertEqual(self.generate()['outcome'], 'published')
        with patch.object(pipe, 'run_local', side_effect=AssertionError('unexpected inference')):
            result = self.generate(slot='strict-next-slot')
        self.assertEqual((result['outcome'], result['reason']), ('empty', 'no_public_development'), result)
        self.assertEqual(len(self.site.posts()), 1)

    def test_channel_alone_never_reaches_writer(self):
        with patch.object(pipe, 'run_local', side_effect=AssertionError('unexpected inference')):
            result = self.generate(topical=False)
        self.assertEqual((result['outcome'], result['reason']), ('empty', 'no_public_development'), result)
        self.assertEqual(self.site.posts(), [])

    def test_internal_only_never_reaches_writer(self):
        with patch.object(pipe, 'run_local', side_effect=AssertionError('unexpected inference')):
            result = self.generate(publisher=False)
        self.assertEqual((result['outcome'], result['reason']), ('empty', 'no_public_development'), result)
        self.assertEqual(self.site.posts(), [])

    def two_sources(self):
        self.private_match()
        rows = (fixtures.APPLE_1, fixtures.APPLE_2)
        self.site.feeds = {fixtures.pf.CHANNELS['Apple development'][0]: fixtures.rss(rows)}
        return rows

    def test_one_scheduled_request_publishes_two_exact_source_revisions(self):
        first, second = self.two_sources()
        result = self.generate({'items': [brief(TITLE_2, BODY_2, second[0]),
                                          brief(index=first[0])]}, articles=(first, second))
        self.assertEqual((result['outcome'], result['accepted'], result['model_attempts']),
                         ('published', 2, 1), result)
        posts = self.site.posts()
        self.assertEqual({(post['title'], post['blocks'][0]['destination']) for post in posts},
                         {(TITLE, first[1]), (TITLE_2, second[1])})
        edition, = {post['edition_id'] for post in posts}
        row = self.store.db.execute("SELECT payload FROM publication_revisions "
                                    "WHERE entity_kind='feed_edition' AND id=?", (edition,)).fetchone()
        self.assertEqual(set(json.loads(row[0])['post_ids']), {post['id'] for post in posts})
        for post in posts:
            public = post['sources'][0]
            source = self.store.db.execute('SELECT revision, text FROM evidence_records WHERE id=?',
                                           (public['record_id'],)).fetchone()
            self.assertEqual(public['revision'], source[0])
            self.assertIn(post['blocks'][0]['destination'], source[1])
        with patch.object(pipe, 'run_local', side_effect=AssertionError('replay spent writer budget')):
            replay = self.generate(articles=(first, second))
        self.assertEqual((replay['outcome'], replay['model_attempts']), ('replayed', 0), replay)
        self.assertEqual({post['id'] for post in self.site.posts()}, {post['id'] for post in posts})

    def test_bad_copy_does_not_block_independent_valid_copy(self):
        first, second = self.two_sources()
        result = self.generate({'items': [brief(index=first[0]), brief(second[0], second[2], second[0])]},
                               articles=(first, second))
        self.assertEqual((result['outcome'], result['accepted'], result['rejected']), ('published', 1, 1), result)
        self.assertEqual(result['funnel']['guard']['rejected_by_reason']['public_copy_rejected'], 1)
        self.assertEqual([post['title'] for post in self.site.posts()], [TITLE])

    def test_disclosure_and_repeated_headline_are_not_editorial_copy(self):
        first, second = self.two_sources()
        for slot, body in (
            ('model-rationale', BODY_2 + ' Why I created this post: It matches your interests.'),
            ('legacy-join', BODY_2 + ' For you, this connects to your records.'),
            ('headline-repeat', TITLE_2 + '. ' + BODY_2),
        ):
            with self.subTest(slot=slot):
                output = pipe.feed_recipe.validate_public_output(
                    {'items': [brief(), brief(TITLE_2, body, 1)], 'counts': counts()},
                    sources=[(first[0], first[2]), (second[0], second[2])])
                self.assertEqual(output.copies, {0: (TITLE, BODY)})
                self.assertEqual(output.rejected_by_reason, {'public_copy_rejected': 1})

    def test_mobile_copy_limits_do_not_change_source_headline_budget(self):
        recipe = pipe.feed_recipe
        source = ('Public report on beta checks ' + 'x' * 90, fixtures.APPLE_1[2])
        self.assertGreater(len(source[0]), recipe.PUBLIC_TITLE_MAX)
        self.assertLessEqual(len(source[0]), recipe.PUBLIC_SOURCE_HEADLINE_MAX)
        for title, body, accepted in (
            (TITLE, BODY, True),
            (TITLE + ' extra' * 15, BODY, False),
            (TITLE, BODY + ' Another section adds detail.' * 10, False),
        ):
            with self.subTest(accepted=accepted, title_length=len(title), body_length=len(body)):
                result = recipe.validate_public_output(
                    {'items': [brief(title, body)], 'counts': counts()}, sources=[source])
                self.assertEqual(bool(result.copies), accepted)

    def test_missing_is_empty_but_wrong_language_is_rejected(self):
        for verdict, outcome, reason, stage in [('missing', 'empty', 'no_output', 'model'),
                                                ('wrong_language', 'failed', 'output_rejected', 'guard')]:
            with self.subTest(verdict=verdict):
                result = self.generate({'items': [], 'counts': counts(**{verdict: 1})}, slot=verdict)
                self.assertEqual((result['outcome'], result['reason'], result['empty_reason']['stage']),
                                 (outcome, reason, stage), result)
                self.assertEqual(result['funnel']['model']['public_writer'][verdict], 1)
                self.assertEqual(result['funnel']['model']['empty_attempts'], int(verdict == 'missing'))
                self.assertNotIn(TITLE, json.dumps(result))
        self.assertEqual(self.site.posts(), [])

    def test_model_cannot_reuse_same_authored_copy_across_sources(self):
        first, second = self.two_sources()
        result = self.generate({'items': [brief(index=first[0]), brief(index=second[0])]},
                               articles=(first, second))
        self.assertEqual((result['outcome'], result['accepted'], result['rejected']), ('published', 1, 1), result)
        reasons = result['funnel']['guard']['rejected_by_reason']
        self.assertEqual(reasons.get('public_copy_repeat', 0) + reasons.get('same_fact_duplicate', 0), 1)

    def test_invalid_or_duplicate_indexes_are_not_reassigned(self):
        sources = ((fixtures.APPLE_1[0], fixtures.APPLE_1[2]), (fixtures.APPLE_2[0], fixtures.APPLE_2[2]),
                   ('Other public headline', 'A different source excerpt.'))
        output = pipe.feed_recipe.validate_public_output(
            {'items': [brief(index=True), brief(index=-1), brief(TITLE_2, BODY_2, 1)], 'counts': counts()},
            sources=sources)
        self.assertEqual(output.copies, {1: (TITLE_2, BODY_2)})
        self.assertEqual(output.rejected_by_reason, {'public_source_index': 2})
        output = pipe.feed_recipe.validate_public_output(
            {'items': [brief(), brief(), brief(TITLE_2, BODY_2, 1)], 'counts': counts()}, sources=sources)
        self.assertEqual(output.copies, {1: (TITLE_2, BODY_2)})
        self.assertEqual(output.rejected_by_reason, {'public_duplicate_source': 2})

    def test_wrong_language_only_drops_its_own_brief(self):
        first, second = self.two_sources()
        result = self.generate({'items': [brief(index=first[0])], 'counts': counts(wrong_language=1)},
                               articles=(first, second))
        self.assertEqual((result['outcome'], result['accepted'], result['rejected']), ('published', 1, 1), result)
        self.assertEqual(result['funnel']['guard']['rejected_by_reason']['writer_wrong_language'], 1)
        self.assertEqual([post['title'] for post in self.site.posts()], [TITLE])

    def test_copy_from_a_different_source_cannot_claim_this_source_index(self):
        sources = tuple((article[0], article[2]) for article in (fixtures.APPLE_1, fixtures.APPLE_2))
        output = pipe.feed_recipe.validate_public_output(
            {'items': [brief(TITLE_2, BODY_2 + ' ' + fixtures.APPLE_2[2]), brief(TITLE_2, BODY_2, 1)],
             'counts': counts()}, sources=sources)
        self.assertEqual(output.copies, {1: (TITLE_2, BODY_2)})
        self.assertEqual(output.rejected_by_reason, {'public_copy_rejected': 1})

    def test_legacy_or_forged_receipt_fails_closed(self):
        sources = ((fixtures.APPLE_1[0], fixtures.APPLE_1[2]),)
        for payload in [{'items': [brief()]}, {'items': [brief()], 'counts': counts(missing=1)},
                        {'items': [], 'counts': counts(missing=True)},
                        {'items': [], 'counts': dict(counts(missing=1), detail=PRIVATE)}]:
            with self.subTest(payload=payload):
                with self.assertRaises(ValueError):
                    pipe.feed_recipe.validate_public_output(payload, sources=sources)
