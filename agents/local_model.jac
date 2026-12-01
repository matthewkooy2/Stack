"""Operator-selected local inference; bounded transport and strict structured proposals."""
import ipaddress;
import json;
import os;
import time;
import socket;
import from threading { Event, Lock, Timer }
import from urllib.parse { urlsplit }
import from http.client { HTTPConnection, HTTPSConnection, HTTPException, HTTPResponse }
import from agents.contracts { MODEL_OUTPUT_TOKENS, model_context_limit, model_request_size }
import agents.overflow_warm as warm;

with entry {
    RESPONSE_LIMIT = 262144;
    OUTPUT_LIMIT = 65536;
    CONTEXT_MESSAGE = 'This task exceeds the local model context limit. Increase the configured context and load the model with that context before retrying.';
    TIMEOUT_MESSAGE = 'Local inference timed out. Check model capacity before retrying.';
    UNAVAILABLE_MESSAGE = 'The local model service or selected model is unavailable. Start the service and check the model before retrying.';
    REJECTED_MESSAGE = 'The local model service rejected the request. Check the selected model and local service authorization.';
    # Local failures that a second Stack-operated GPU can absorb. Cancellation, context,
    # schema and format errors are never retried elsewhere.
    OVERFLOW_RETRYABLE = [TIMEOUT_MESSAGE, UNAVAILABLE_MESSAGE, REJECTED_MESSAGE];
    _slot_gate = Lock();
    _slots: dict[int, any] = {};
}

"""One local inference request. Closing its socket signals cancellation to the model server."""
obj InferenceCancellation {
    has gate: Lock, stopped: bool = False, disconnect: Callable[[], None] | None = None;

    def bind(disconnect: Callable[[], None] | None) -> None {
        with self.gate {
            self.disconnect = disconnect;
            if self.stopped and disconnect is not None { disconnect(); }
        }
    }

    def stop() -> None {
        with self.gate {
            self.stopped = True;
            disconnect = self.disconnect;
            if disconnect is not None { disconnect(); }
        }
    }

    def check() -> None {
        with self.gate {
            if self.stopped { raise ValueError('Cancelled'); }
        }
    }
}

"""The context window the server reports for the configured model (NInfer and vLLM-style
/v1/models), or None when it does not say. Never raises: planning falls back to config."""
def served_context(c: dict[str, any]) -> int | None {
    if c.get('provider') != 'lmstudio' {
        return None;
    }
    try {
        parts = urlsplit(origin(c['provider'], c.get('local_model_url', '')));
        connection = HTTPSConnection(parts.hostname, parts.port, timeout=5)
            if parts.scheme == 'https'
            else HTTPConnection(parts.hostname, parts.port, timeout=5);
        headers = {'Accept': 'application/json'};
        token = os.environ.get('STACK_LOCAL_MODEL_API_KEY', '');
        if token {
            headers['Authorization'] = 'Bearer ' + token;
        }
        try {
            connection.request('GET', '/v1/models', headers=headers);
            response = connection.getresponse();
            body = response.read(65536);
            status = response.status;
        } finally {
            connection.close();
        }
        if status != 200 {
            return None;
        }
        for item in json.loads(body).get('data', []) {
            if isinstance(item, `dict) and item.get('id') == c['model'] {
                for key in ['context_length', 'max_model_len', 'context_window'] {
                    value = item.get(key);
                    if isinstance(value, int) and not isinstance(value, bool) and value >= 1024 {
                        return value;
                    }
                }
            }
        }
    } except Exception {
        return None;
    }
    return None;
}

def origin(provider: str, value: str = '') -> str {
    default_url = 'http://127.0.0.1:11434'
        if provider == 'ollama'
        else 'http://127.0.0.1:1234';
    try {
        parts = urlsplit(value or default_url);
        host = parts.hostname or '';
        if host == 'localhost' {
            host = '127.0.0.1';
        }
        address = ipaddress.ip_address(host);
        allowed = address.is_loopback
            or `any(
                address in ipaddress.ip_network(n)
                for n in ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7']
            );
        if provider not in ['ollama', 'lmstudio']
            or parts.scheme not in ['http', 'https']
            or not allowed
            or parts.username is not None
            or parts.password is not None
            or parts.path not in ['', '/']
            or parts.query
            or parts.fragment
            or not parts.port {
            raise ValueError('Invalid local inference origin.');
        }
        rendered = '[' + host + ']' if ':' in host else host;
        return parts.scheme + '://' + rendered + ':' + str(parts.port);
    } except ValueError {
        raise ValueError(
            'Set a local model HTTP(S) origin with an explicit port on loopback or a private IP, without credentials, path, query or fragment.'
        ) from None;
    }
}


def unique_object(pairs: list[tuple[str, any]]) -> dict[str, any] {
    value: dict[str, any] = {};
    for (key, item) in pairs {
        if key in value {
            raise ValueError('Duplicate local model JSON field.');
        }
        value[key] = item;
    }
    return value;
}

def invalid_number(value: str) -> any {
    raise ValueError('Invalid local model JSON number.');
}

def decode(text: str) -> any {
    try {
        return json.loads(
            text, object_pairs_hook=unique_object, parse_constant=invalid_number
        );
    } except (ValueError, RecursionError) {
        raise ValueError('The local model returned invalid JSON.') from None;
    }
}

# These are the schema keywords used by Stack's structured workflows. Fail closed
# if a future schema adds a constraint this validator does not implement.
def validate(value: any, schema: dict[str, any], depth: int = 0) {
    if depth > 32
        or not (
            `set(schema)
            <= {
                'type',
                'properties',
                'required',
                'additionalProperties',
                'items',
                'enum',
                'minimum',
                'maximum',
                'maxItems'
            }
        ) {
        raise ValueError('Unsupported local model schema.');
    }
    kind = schema['type'];
    if kind == 'object' {
        if not isinstance(value, `dict) {
            raise ValueError('Local model output does not match the schema.');
        }
        props = schema['properties'];
        if not (`set(schema['required']) <= `set(value))
            or (
                schema.get('additionalProperties') is False
                and not (`set(value) <= `set(props))
            ) {
            raise ValueError('Local model output has missing or unexpected fields.');
        }
        for (key, item) in value.items() {
            validate(item, props[key], depth + 1);
        }
    } elif kind == 'array' {
        if not isinstance(value, `list) or len(value) > schema.get('maxItems', 1000) {
            raise ValueError('Local model output does not match the array schema.');
        }
        for item in value {
            validate(item, schema['items'], depth + 1);
        }
    } elif kind == 'string' {
        if not isinstance(value, str) {
            raise ValueError('Local model output does not match the text schema.');
        }
    } elif kind == 'integer' {
        if `type(value) is not int
            or value < schema.get('minimum', -2147483648)
            or value > schema.get('maximum', 2147483647) {
            raise ValueError('Local model output does not match the score schema.');
        }
    } else {
        raise ValueError('Unsupported local model schema type.');
    }
    if 'enum' in schema and value not in schema['enum'] {
        raise ValueError('Local model output has an invalid choice.');
    }
}

"""A Stack-operated OpenAI-compatible GPU endpoint (for example a Runpod serverless vLLM
worker) that takes local requests when the local GPU is busy or failing. Configured only by
environment, so the API key stays in the private service env; None when not configured."""
def overflow() -> dict[str, any] | None {
    url = os.environ.get('STACK_OVERFLOW_URL', '').strip();
    model = os.environ.get('STACK_OVERFLOW_MODEL', '').strip();
    key = os.environ.get('STACK_OVERFLOW_API_KEY', '').strip();
    if not url or not model or not key { return None; }
    parts = urlsplit(url);
    if parts.scheme != 'https' or not parts.hostname or parts.username is not None
        or parts.password is not None or parts.query or parts.fragment {
        raise ValueError('Invalid overflow inference URL. Use an https OpenAI-compatible base URL.');
    }
    def number(name: str, fallback: int, low: int, high: int) -> int {
        try { value = int(os.environ.get(name, '') or fallback); }
        except ValueError { value = fallback; }
        return min(high, max(low, value));
    }
    return {
        'base': 'https://' + parts.hostname + ':' + str(parts.port or 443),
        'prefix': parts.path.rstrip('/'),
        'model': model,
        'key': key,
        # A cold serverless worker needs about two minutes to load; warm requests take seconds.
        'timeout': number('STACK_OVERFLOW_TIMEOUT', 120, 10, 170),
        # Fail over quickly so a slow local GPU plus the overflow stays inside the worker lease.
        'local_timeout': number('STACK_OVERFLOW_LOCAL_TIMEOUT', 40, 5, 90),
        # Local requests at once per process before new ones go straight to the overflow; 0 = no limit.
        'local_in_flight': number('STACK_LOCAL_MAX_IN_FLIGHT', 2, 0, 64)
    };
}

def _local_slots(limit: int) -> any {
    if limit <= 0 { return None; }
    import from threading { BoundedSemaphore }
    with _slot_gate {
        if limit not in _slots { _slots[limit] = BoundedSemaphore(limit); }
        return _slots[limit];
    }
}

"""Local inference, spilling to the overflow GPU when local capacity is full or a local
attempt fails for capacity reasons. Without overflow configuration this is one local attempt."""
def complete(
    step: str,
    system: str,
    prompt: str,
    schema: dict[str, any],
    c: dict[str, any],
    received: any,
    cancellation: InferenceCancellation | None = None
) -> dict[str, any] {
    spill = overflow();
    if spill is None {
        return _attempt(step, system, prompt, schema, c, received, cancellation, None, 0);
    }
    slots = _local_slots(spill['local_in_flight']);
    if slots is not None and not slots.acquire(blocking=False) {
        return _attempt(step, system, prompt, schema, c, received, cancellation, spill, 0);
    }
    try {
        # Start an overflow worker while local capacity fills, so a spilled request finds
        # it warm (#191). Returns at once; the ping runs in the background.
        warm.local_started(spill);
        return _attempt(step, system, prompt, schema, c, received, cancellation, None, spill['local_timeout']);
    } except ValueError as exc {
        if str(exc) not in OVERFLOW_RETRYABLE { raise; }
        if cancellation is not None { cancellation.check(); }
        return _attempt(step, system, prompt, schema, c, received, cancellation, spill, 0);
    } finally {
        warm.local_finished();
        if slots is not None { slots.release(); }
    }
}

"""Start an overflow worker when this many AI tasks wait for a worker (#191). Returns at
once and never raises, so a claim is never delayed or failed by warming."""
def warm_for_queue(depth: int) -> None {
    try {
        warm.queued(overflow(), depth);
    } except Exception {
        ;
    }
}

def _attempt(
    step: str,
    system: str,
    prompt: str,
    schema: dict[str, any],
    c: dict[str, any],
    received: any,
    cancellation: InferenceCancellation | None,
    spill: dict[str, any] | None,
    local_timeout: int
) -> dict[str, any] {
    # The overflow speaks the OpenAI chat format whatever the local provider is.
    provider = 'lmstudio' if spill is not None else c['provider'];
    base = spill['base'] if spill is not None else origin(provider, c.get('local_model_url', ''));
    if spill is not None { c = {**c, 'model': spill['model']}; }
    if not c['model'].strip() {
        raise ValueError('Choose an installed local model.');
    }
    context_tokens = model_context_limit(c);
    output_tokens = min(c['max_output_tokens'], MODEL_OUTPUT_TOKENS);
    if model_request_size(system, prompt, schema, output_tokens) > context_tokens {
        raise ValueError(CONTEXT_MESSAGE);
    }
    messages = [
        {'role': 'system', 'content': system},
        {'role': 'user', 'content': prompt}
    ];
    if provider == 'ollama' {
        path = '/api/chat';
        payload = {
            'model': c['model'],
            'messages': messages,
            'format': schema,
            'stream': False,
            'think': False,
            'options': {
                'temperature': 0,
                'num_predict': output_tokens,
                'num_ctx': context_tokens
            }
        };
    } else {
        path = (spill['prefix'] if spill is not None else '/v1') + '/chat/completions';
        payload = {
            'model': c['model'],
            'messages': messages,
            'temperature': 0,
            'stream': False,
            'max_tokens': output_tokens,
            'response_format': {
                'type': 'json_schema',
                'json_schema': {
                    'name': 'stack_' + step,
                    'strict': True,
                    'schema': schema
                }
            }
        };
    }
    # Coaching and interview coaching send their schema but keep any nonempty reply;
    # agents.coaching decides between structured and prose (#112, #133).
    plain = step == 'coach' or step in ['interview_turn', 'interview_coach'];
    headers = {'Content-Type': 'application/json', 'Accept': 'application/json'};
    token = spill['key'] if spill is not None else os.environ.get('STACK_LOCAL_MODEL_API_KEY', '');
    if token {
        headers['Authorization'] = 'Bearer ' + token;
    }
    seconds = spill['timeout'] if spill is not None else min(90, max(5, c.get('local_model_timeout', 90)));
    if local_timeout { seconds = min(seconds, local_timeout); }
    deadline = time.monotonic() + seconds;
    parts = urlsplit(base);
    connection = HTTPSConnection(parts.hostname, parts.port, timeout=seconds)
        if parts.scheme == 'https'
        else HTTPConnection(parts.hostname, parts.port, timeout=seconds);
    expired = Event();
    watched: list[socket.socket | None] = [None];
    def disconnect() -> None {
        transport = watched[0] or connection.sock;
        if transport is not None {
            try {
                transport.shutdown(socket.SHUT_RDWR);
            } except OSError {
                ;
            }
        }
    }
    def abort() {
        expired.set();
        disconnect();
        connection.close();
    }
    timer = Timer(seconds, abort);
    timer.daemon = True;
    chunks = [];
    size = 0;
    timer.start();
    try {
        # Direct HTTP connections never consult proxies or follow redirects.
        # The watchdog bounds connect, request writes, and response headers too.
        if cancellation is not None {
            cancellation.check();
            cancellation.bind(disconnect);
            # Open explicitly so cancellation can also shut down a blocked request write.
            connection.connect();
            watched[0] = connection.sock;
            cancellation.check();
        }
        connection.request(
            'POST', path, body=json.dumps(payload).encode(), headers=headers
        );
        watched[0] = connection.sock;
        with connection.getresponse() as incoming {
            response = incoming as HTTPResponse;
            if expired.is_set() or time.monotonic() > deadline { raise TimeoutError(); }
            if response.status != 200 {
                # A server holding less context than configured rejects the prompt; say so
                # distinctly so callers can plan a smaller request instead of truncating.
                detail = response.read(4096).lower();
                if response.status in [400, 413] and b'context' in detail {
                    raise ValueError(CONTEXT_MESSAGE);
                }
                raise ValueError(REJECTED_MESSAGE);
            }
            if response.headers.get_content_type() != 'application/json' {
                raise ValueError(
                    'The local model service returned an unsupported response format.'
                );
            }
            while True {
                if response.isclosed() {
                    if response.length not in [None, 0] {
                        raise ValueError('The local model response was truncated.');
                    }
                    break;
                }
                remaining = deadline - time.monotonic();
                if remaining <= 0 or expired.is_set() {
                    raise TimeoutError();
                }
                transport = watched[0];
                if transport is None {
                    raise ValueError(
                        'The local model connection closed before completion.'
                    );
                }
                transport.settimeout(remaining);
                chunk = response.read1(min(16384, RESPONSE_LIMIT + 1 - size));
                if not chunk {
                    if response.length not in [None, 0] {
                        raise ValueError('The local model response was truncated.');
                    }
                    break;
                }
                size += len(chunk);
                if size > RESPONSE_LIMIT {
                    raise ValueError(
                        'The local model response exceeded the output limit.'
                    );
                }
                chunks.append(chunk);
            }
        }
        if expired.is_set() or time.monotonic() > deadline {
            raise TimeoutError();
        }
    } except TimeoutError {
        if cancellation is not None { cancellation.check(); }
        raise ValueError(TIMEOUT_MESSAGE) from None;
    } except (OSError, HTTPException) {
        if cancellation is not None { cancellation.check(); }
        if expired.is_set() { raise ValueError(TIMEOUT_MESSAGE) from None; }
        raise ValueError(UNAVAILABLE_MESSAGE) from None;
    } finally {
        timer.cancel();
        if cancellation is not None { cancellation.bind(None); }
        connection.close();
    }
    if cancellation is not None { cancellation.check(); }
    body = b''.join(chunks);
    received(body.decode('utf-8', errors='replace'), 'provider_json');
    try {
        raw = body.decode('utf-8');
    } except UnicodeError {
        raise ValueError('The local model returned invalid UTF-8.') from None;
    }
    result = decode(raw);
    if not isinstance(result, `dict) or result.get('error') {
        raise ValueError(
            'The local model service rejected the request. Check the selected model.'
        );
    }
    if provider == 'ollama' {
        if not plain and (result.get('done') is not True or result.get('done_reason') != 'stop') {
            raise ValueError('The local model did not complete this step.');
        }
        message = result.get('message');
    } else {
        choices = result.get('choices');
        if not isinstance(choices, `list)
            or len(choices) != 1
            or not isinstance(choices[0], `dict)
            or (not plain and choices[0].get('finish_reason') != 'stop') {
            raise ValueError('The local model did not complete this step.');
        }
        message = choices[0].get('message');
    }
    if not isinstance(message, `dict)
        or (not plain and (message.get('tool_calls') or message.get('refusal'))) {
        raise ValueError('The local model did not return a structured proposal.');
    }
    text = message.get('content');
    model = result.get('model');
    if not isinstance(text, str)
        or not text.strip()
        or len(text.encode()) > OUTPUT_LIMIT
        or (not plain and (not isinstance(model, str) or not model.strip())) {
        raise ValueError(
            'The local model returned no text, exceeded its output limit, or omitted required service metadata. Please retry.'
        );
    }
    if not plain {
        data = decode(text);validate(data, schema);
    }
    model = model if isinstance(model, str) else c['model'];
    return {'text': text, 'model': model, 'id': result.get('id', ''), 'usage': {},
        'route': 'overflow' if spill is not None else 'local'};
}
