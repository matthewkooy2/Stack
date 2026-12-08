"""Reviewed practice fixtures and deterministic execution contracts."""
import json;
with entry {
    PROBLEMS = [
        {
            'id': 'two-sum',
            'track': 'Technical',
            'topic': 'Algorithms',
            'title': 'Find a pair',
            'minutes': 20,
            'prompt': 'Return indices of two distinct values that sum to target, or an empty list. Any valid pair is accepted.',
            'languages': ['python', 'cpp'],
            'hints': [
                'Start with two loops.',
                'Store previously seen values in a map.'
            ],
            'starter': {
                'python': 'def solve(nums, target):\n    return []\n',
                'cpp': 'vector<int> solve(vector<int> nums, int target) {\n    return {};\n}\n'
            },
            'tests': [
                {'args': [[2, 7, 11, 15], 9]},
                {'args': [[3, 3], 6]},
                {'args': [[], 1]},
                {'args': [[-2, 4, 8], 6]},
                {'args': [[1, 2], 9]}
            ]
        },
        {
            'id': 'brackets',
            'track': 'Technical',
            'topic': 'Data structures',
            'title': 'Balanced brackets',
            'minutes': 15,
            'prompt': 'Return whether (), [], and {} are balanced and properly nested. Empty input is valid.',
            'languages': ['python', 'cpp'],
            'hints': [
                'Remember unmatched opening brackets.',
                'A stack preserves nesting order.'
            ],
            'starter': {
                'python': 'def solve(text):\n    return False\n',
                'cpp': 'bool solve(string text) {\n    return false;\n}\n'
            },
            'tests': [
                {'args': ['([])'], 'expected': True},
                {'args': ['([)]'], 'expected': False},
                {'args': [''], 'expected': True},
                {'args': [']'], 'expected': False},
                {'args': ['(('], 'expected': False}
            ]
        },
        {
            'id': 'sql-funnel',
            'track': 'Technical',
            'topic': 'SQL',
            'title': 'Application funnel',
            'minutes': 15,
            'prompt': 'Table applications(id INTEGER, company TEXT, status TEXT). Return company and COUNT(*) AS total for companies with at least two applications, ordered by total descending, then company ascending.',
            'languages': ['sql'],
            'hints': ['Group rows by company.', 'Use HAVING for the aggregate filter.'],
            'starter': {
                'sql': 'SELECT company, COUNT(*) AS total\nFROM applications\nGROUP BY company;'
            },
            'tests': [
                {
                    'rows': [
                        [1, 'Acme', 'Submitted'],
                        [2, 'Acme', 'Interview'],
                        [3, 'Beta', 'Submitted']
                    ],
                    'expected': [['Acme', 2]]
                },
                {'rows': [], 'expected': []},
                {
                    'rows': [
                        [1, 'B', 'Submitted'],
                        [2, 'B', 'Submitted'],
                        [3, 'A', 'Submitted'],
                        [4, 'A', 'Rejected']
                    ],
                    'expected': [['A', 2], ['B', 2]]
                }
            ]
        },
        {
            'id': 'debug-endpoint',
            'track': 'Technical',
            'topic': 'Debugging',
            'title': 'Investigate a slow endpoint',
            'minutes': 15,
            'prompt': 'A job-search endpoint slows from 100 ms to 4 s as saved applications grow. Explain your investigation, measurements, likely causes, and how you would verify a fix.',
            'languages': [],
            'hints': ['Separate database, application, and network time.']
        },
        {
            'id': 'review-cache',
            'track': 'Technical',
            'topic': 'Code review',
            'title': 'Review a shared cache',
            'minutes': 15,
            'prompt': 'A server caches GET /applications responses using only the URL as its key. Review correctness, privacy, invalidation, and concurrency risks. Propose and test a fix.',
            'languages': [],
            'hints': ['What happens when two different users request the same URL?']
        },
        {
            'id': 'fundamentals',
            'track': 'Technical',
            'topic': 'CS fundamentals',
            'title': 'Transactions and concurrency',
            'minutes': 15,
            'prompt': 'Two workers try to submit the same application. Explain transaction isolation, locks, idempotency, and why an external HTTP request cannot simply be rolled back.',
            'languages': [],
            'hints': [
                'What if the server receives the request but the response is lost?'
            ]
        },
        {
            'id': 'design-tracker',
            'track': 'Technical',
            'topic': 'System design',
            'title': 'Design an application tracker',
            'minutes': 40,
            'prompt': 'Design a job application tracker with email synchronization, reminders, and 100,000 users. Clarify requirements, draw components and data flow, then discuss deduplication, access control, failure recovery, and scaling.',
            'languages': [],
            'hints': [
                'Begin with requirements and expected traffic.',
                'Separate durable state from external side effects.'
            ]
        },
        {
            'id': 'role-specific',
            'track': 'Technical',
            'topic': 'Role-specific',
            'title': 'Explain a job requirement',
            'minutes': 15,
            'prompt': 'Choose a technical requirement from the linked job. Explain the concept, a concrete example, failure modes, and tradeoffs. Identify what you still need to learn.',
            'languages': [],
            'hints': [
                'Connect the requirement to verified experience, without inventing an example.'
            ]
        },
        {
            'id': 'project',
            'track': 'Behavioral',
            'topic': 'Ownership',
            'title': 'Tell your project story',
            'minutes': 5,
            'prompt': 'Tell me about a project you are proud of. What did you personally contribute, what tradeoff did you make, and what did you learn?',
            'languages': [],
            'hints': [
                'Use Situation, Task, Action, Result.',
                'Distinguish your work from the team’s work.'
            ]
        },
        {
            'id': 'disagreement',
            'track': 'Behavioral',
            'topic': 'Collaboration',
            'title': 'Work through disagreement',
            'minutes': 5,
            'prompt': 'Tell me about a disagreement with a teammate. How did you listen, gather evidence, and reach a decision?',
            'languages': [],
            'hints': ['Explain the shared goal without assigning blame.']
        },
        {
            'id': 'setback',
            'track': 'Behavioral',
            'topic': 'Growth',
            'title': 'Learn from a setback',
            'minutes': 5,
            'prompt': 'Describe a mistake, how you responded, and a concrete change you made afterward.',
            'languages': [],
            'hints': [
                'Choose a real example; a useful lesson does not require invented metrics.'
            ]
        },
        {
            'id': 'lead-without-title',
            'track': 'Behavioral',
            'topic': 'Leadership',
            'title': 'Lead without the title',
            'minutes': 5,
            'prompt': 'Tell me about a time you led a group toward a goal when you had no formal authority over them.',
            'languages': [],
            'hints': [
                'Name what you did to get people moving, not only what the group achieved.',
                'Say how you knew it worked, even if the result was small.'
            ]
        },
        {
            'id': 'work-through-conflict',
            'track': 'Behavioral',
            'topic': 'Conflict',
            'title': 'Work through a conflict',
            'minutes': 5,
            'prompt': 'Describe a conflict with a teammate or classmate, how you handled it, and where the relationship ended up.',
            'languages': [],
            'hints': [
                'Describe the other person fairly; interviewers listen for empathy.',
                'Focus on what you said and did, then what changed.'
            ]
        },
        {
            'id': 'handle-ambiguity',
            'track': 'Behavioral',
            'topic': 'Ambiguity',
            'title': 'Move forward without clear direction',
            'minutes': 5,
            'prompt': 'Tell me about a time the goal or instructions were unclear. How did you decide what to do first?',
            'languages': [],
            'hints': [
                'Show how you narrowed the problem: questions you asked, assumptions you checked.',
                'End with what you would do the same way next time.'
            ]
        },
        {
            'id': 'own-a-failure',
            'track': 'Behavioral',
            'topic': 'Failure',
            'title': 'Own a failure',
            'minutes': 5,
            'prompt': 'Describe a project or task that failed. What was your part in it, and what did you do next?',
            'languages': [],
            'hints': [
                'Pick a failure that mattered, and own your share of it plainly.',
                'Spend most of the answer on recovery and what you changed.'
            ]
        },
        {
            'id': 'prioritize-deadlines',
            'track': 'Behavioral',
            'topic': 'Prioritization',
            'title': 'Prioritize competing deadlines',
            'minutes': 5,
            'prompt': 'Tell me about a time you had more work than time. How did you decide what to do first and what to drop?',
            'languages': [],
            'hints': [
                'Name the criteria you used to rank the work.',
                'Mention who you told about the tradeoff and when.'
            ]
        },
        {
            'id': 'act-on-feedback',
            'track': 'Behavioral',
            'topic': 'Feedback',
            'title': 'Act on hard feedback',
            'minutes': 5,
            'prompt': 'Describe critical feedback you received, how you reacted at first, and what you changed because of it.',
            'languages': [],
            'hints': [
                'An honest first reaction is fine; the change afterward is the point.',
                'Give a concrete sign that the change stuck.'
            ]
        },
        {
            'id': 'serve-a-customer',
            'track': 'Behavioral',
            'topic': 'Customer focus',
            'title': 'Put the user first',
            'minutes': 5,
            'prompt': 'Tell me about a time you went out of your way to understand or help a customer, user or client.',
            'languages': [],
            'hints': [
                'Explain what the person actually needed, not only what they asked for.',
                'Say how you confirmed that your help worked for them.'
            ]
        },
        {
            'id': 'why-this-company',
            'track': 'Behavioral',
            'topic': 'Motivation',
            'title': 'Why this company',
            'minutes': 5,
            'prompt': 'Why do you want to work here, and why this role in particular?',
            'languages': [],
            'hints': [
                'Connect one specific thing about the company to one specific thing about you.',
                'Avoid answers that would fit any company in the industry.'
            ]
        },
        {
            'id': 'help-the-team',
            'track': 'Behavioral',
            'topic': 'Teamwork',
            'title': 'Help a team succeed',
            'minutes': 5,
            'prompt': 'Tell me about a time you helped a team succeed through work that was not assigned to you.',
            'languages': [],
            'hints': [
                'Make your contribution distinct from the team result.',
                'Mention how teammates responded or what they relied on afterward.'
            ]
        },
        {
            'id': 'learn-quickly',
            'track': 'Behavioral',
            'topic': 'Learning',
            'title': 'Learn something fast',
            'minutes': 5,
            'prompt': 'Describe a time you had to learn an unfamiliar skill or subject quickly to get something done.',
            'languages': [],
            'hints': [
                'Walk through how you learned: sources, practice, people you asked.',
                'Close with what you delivered and how well it held up.'
            ]
        }
    ];
}
def problem(problem_id: str) -> dict[(str, any)] {
    for p in PROBLEMS {
        if (p['id'] == problem_id) {
            return p;
        }
    }
    # Practice-library questions are coached like behavioral problems but stay out of catalog().
    import from agents.practice { question }
    return question(problem_id);
}
def catalog() -> list[dict[(str, any)]] {
    return [
        {
            k: v
            for (k, v) in p.items()
            if (k != 'tests')
        } for p in PROBLEMS
    ];
}
def validate_session(data: dict[(str, any)]) -> dict[(str, any)] {
    p = problem(data.get('problem_id', ''));
    language = data.get('language', '');
    if (language not in (p['languages'] + ([''] if not p['languages'] else []))) {
        raise ValueError('Choose a supported language.');
    }
    out = {'problem_id': p['id'], 'language': language};
    for (field, limit) in [
        ('answer', 30000),
        ('code', 30000),
        ('notes', 10000),
        ('transcript', 30000)
    ] {
        out[field] = str(data.get(field, ''));
        if (len(out[field]) > limit) {
            raise ValueError((field.title() + ' is too long.'));
        }
    }
    canvas = data.get('canvas', {'nodes': [], 'edges': []});
    if (not isinstance(canvas, `dict) or (len(json.dumps(canvas)) > 50000)) {
        raise ValueError('Diagram is too large.');
    }
    out['canvas'] = canvas;
    seconds = data.get('elapsed_seconds', 0);
    if ((`type(seconds) is not int) or not (0 <= seconds <= 86400)) {
        raise ValueError('Invalid elapsed time.');
    }
    out['elapsed_seconds'] = seconds;
    return out;
}
def evaluate_outputs(problem_id: str, values: list[any]) -> dict[str, any] {
    p = problem(problem_id);
    if (len(values) != len(p.get('tests', []))) {
        return {
            'passed': 0,
            'total': len(p.get('tests', [])),
            'error': 'Program did not return one result per test.'
        };
    }
    checks = [];
    for (`test, value) in zip(p['tests'], values) {
        if (problem_id == 'two-sum') {
            (nums, target) = `test['args'];
            exists = `any(
                ((nums[i] + nums[j]) == target) for i in range(len(nums))
                for j in range((i + 1), len(nums))
            );
            valid = (value == []) and not exists;
            if (
                isinstance(value, `list)
                and (len(value) == 2)
                and all((`type(x) is int) for x in value)
            ) {
                (i, j) = value;
                valid = (
                    (i != j)
                    and (0 <= i < len(nums))
                    and (0 <= j < len(nums))
                    and ((nums[i] + nums[j]) == target)
                );
            }
        } else {
            valid = (
                (`type(value) is `type(`test['expected']))
                and (value == `test['expected'])
            );
        }
        checks.append(bool(valid));
    }
    return {
        'passed': sum(checks),
        'total': len(checks),
        'checks': checks,
        'basis': 'Executed fixture tests; this is separate from AI coaching.'
    };
}
