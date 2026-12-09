"""Claude Messages API transport for JSON-schema steps. Policy and validation stay with callers."""
import json
import os
import urllib.error
import urllib.request
from typing import Any, Callable

URL = 'https://api.anthropic.com/v1/messages'
# Claude structured outputs reject some JSON Schema limits; callers' validators still enforce them.
UNSUPPORTED = {'maxItems', 'minItems', 'maxLength', 'minLength', 'pattern', 'format'}


def schema(node: Any) -> Any:
    if isinstance(node, dict):
        return {k: schema(v) for k, v in node.items() if k not in UNSUPPORTED}
    if isinstance(node, list):
        return [schema(v) for v in node]
    return node


def request(model: str, system: str, text: str, json_schema: dict[str, Any], output_tokens: int) -> dict[str, Any]:
    # Thinking is always on for Claude Opus 5.5; low effort keeps extraction fast, with room on top of the answer.
    return {
        'model': model,
        'max_tokens': output_tokens + 8192,
        'system': system,
        'messages': [{'role': 'user', 'content': text}],
        'output_config': {'effort': 'low', 'format': {'type': 'json_schema', 'schema': schema(json_schema)}},
        'fallbacks': 'default',
    }


def send(body: dict[str, Any], timeout: float = 180) -> dict[str, Any]:
    key = os.environ.get('ANTHROPIC_API_KEY', '')
    if not key:
        raise ValueError('The model provider is not configured.')
    req = urllib.request.Request(URL, data=json.dumps(body).encode(), method='POST', headers={
        'x-api-key': key, 'anthropic-version': '2023-06-01',
        'anthropic-beta': 'server-side-fallback-2026-07-01', 'content-type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as response:
            return json.loads(response.read())
    except urllib.error.HTTPError as exc:
        detail = ''
        try:
            detail = json.loads(exc.read()).get('error', {}).get('message', '')[:300]
        except (ValueError, AttributeError, OSError):
            pass
        raise ValueError(f'Claude rejected the request ({exc.code}). {detail}'.strip()) from None
    except (urllib.error.URLError, TimeoutError, OSError):
        raise ValueError('Claude could not be reached. Retry shortly.') from None


def text_of(result: dict[str, Any], lenient: bool = False) -> str:
    stop = result.get('stop_reason')
    if stop == 'refusal':
        raise ValueError('Claude declined this step.')
    if not lenient and stop != 'end_turn':
        raise ValueError('The model did not complete this step.')
    return ''.join(p.get('text', '') for p in result.get('content', []) if p.get('type') == 'text')


def complete(step: str, system: str, text: str, json_schema: dict[str, Any], configuration: dict[str, Any],
             received: Callable[[Any, Any], None]) -> dict[str, Any]:
    """Same result shape as agents.local_model.complete: {'text', 'model'}."""
    result = send(request(configuration['model'], system, text, json_schema, configuration['max_output_tokens']))
    received(json.dumps(result, ensure_ascii=False), 'provider_json')
    return {'text': text_of(result), 'model': result.get('model', configuration['model'])}
