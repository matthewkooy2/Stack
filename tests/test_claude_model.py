import json
import os
import unittest
from unittest import mock

from agents import claude_model


class ClaudeModelTests(unittest.TestCase):
    def test_request_strips_unsupported_limits_and_keeps_shape(self):
        schema = {'type': 'object', 'properties': {'topics': {'type': 'array', 'maxItems': 4, 'items': {'type': 'string', 'maxLength': 9}}},
                  'required': ['topics'], 'additionalProperties': False}
        body = claude_model.request('claude-opus-5-5', 'sys', 'text', schema, 6144)
        sent = body['output_config']['format']['schema']
        self.assertNotIn('maxItems', sent['properties']['topics'])
        self.assertNotIn('maxLength', sent['properties']['topics']['items'])
        self.assertEqual(sent['required'], ['topics'])
        self.assertGreater(body['max_tokens'], 6144)
        self.assertEqual(body['messages'], [{'role': 'user', 'content': 'text'}])

    def test_text_of_checks_stop_reason(self):
        done = {'stop_reason': 'end_turn', 'content': [{'type': 'thinking', 'thinking': ''}, {'type': 'text', 'text': '{"a":1}'}]}
        self.assertEqual(claude_model.text_of(done), '{"a":1}')
        with self.assertRaisesRegex(ValueError, 'declined'):
            claude_model.text_of({'stop_reason': 'refusal', 'content': []})
        with self.assertRaisesRegex(ValueError, 'did not complete'):
            claude_model.text_of({'stop_reason': 'max_tokens', 'content': []})
        self.assertEqual(claude_model.text_of({'stop_reason': 'max_tokens', 'content': []}, lenient=True), '')

    def test_send_requires_key_and_sets_headers(self):
        with mock.patch.dict(os.environ, {'ANTHROPIC_API_KEY': ''}):
            with self.assertRaisesRegex(ValueError, 'not configured'):
                claude_model.send({})
        response = mock.MagicMock()
        response.__enter__.return_value.read.return_value = json.dumps({'stop_reason': 'end_turn'}).encode()
        with mock.patch.dict(os.environ, {'ANTHROPIC_API_KEY': 'test-key'}), \
                mock.patch('urllib.request.urlopen', return_value=response) as urlopen:
            claude_model.send({'model': 'm'})
        req = urlopen.call_args.args[0]
        self.assertEqual(req.full_url, 'https://api.anthropic.com/v1/messages')
        self.assertEqual(req.get_header('X-api-key'), 'test-key')
        self.assertEqual(req.get_header('Anthropic-version'), '2023-06-01')


if __name__ == '__main__':
    unittest.main()
