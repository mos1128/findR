/// P1~P4 对应的严格 JSON Schema 定义（用于协议级 Structured Outputs / `json_schema`）。
///
/// 遵循 OpenAI `strict: true` 与 Anthropic `output_config.format` 共同约束：
/// - 所有 `object` 均声明 `additionalProperties: false`；
/// - 所有属性均列在 `required` 中，可空字段用 `["<type>", "null"]` 表达；
/// - 字段名与 `parse/schema.dart` 逐一对应。
library;

import '../providers/types.dart';

/// P1（录入整理与卡片补充对话）输出 schema。
const JsonSchemaSpec p1JsonSchema = JsonSchemaSpec(
  name: 'findr_card_parse',
  schema: <String, Object?>{
    'type': 'object',
    'additionalProperties': false,
    'properties': <String, Object?>{
      'category': <String, Object?>{
        'type': <String>['string', 'null'],
      },
      'entity': <String, Object?>{'type': 'string'},
      'aliases': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'path': <String, Object?>{
        'type': <String>['array', 'null'],
        'items': <String, Object?>{'type': 'string'},
      },
      'path_matched': <String, Object?>{
        'type': <String>['boolean', 'null'],
      },
      'path_suggestion': <String, Object?>{
        'type': <String>['string', 'null'],
      },
      'steps': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'desc': <String, Object?>{'type': 'string'},
      'tags': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'confidence': <String, Object?>{
        'type': <String>['number', 'null'],
      },
      'missing': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'ask': <String, Object?>{'type': 'string'},
      'reply': <String, Object?>{'type': 'string'},
    },
    'required': <String>[
      'category',
      'entity',
      'aliases',
      'path',
      'path_matched',
      'path_suggestion',
      'steps',
      'desc',
      'tags',
      'confidence',
      'missing',
      'ask',
      'reply',
    ],
  },
);

/// P2（检索意图规划）输出 schema。
const JsonSchemaSpec p2JsonSchema = JsonSchemaSpec(
  name: 'findr_search_plan',
  schema: <String, Object?>{
    'type': 'object',
    'additionalProperties': false,
    'properties': <String, Object?>{
      'mode': <String, Object?>{
        'type': 'string',
        'enum': <String>['locate', 'advise'],
      },
      'intent': <String, Object?>{
        'type': 'string',
        'enum': <String>['find_item', 'list_todo', 'find_procedure', 'browse', 'unknown'],
      },
      'keywords': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'synonyms': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'category': <String, Object?>{
        'type': <String>['string', 'null'],
      },
      'path_prefix': <String, Object?>{
        'type': <String>['array', 'null'],
        'items': <String, Object?>{'type': 'string'},
      },
      'time_hint': <String, Object?>{
        'type': <String>['string', 'null'],
        'enum': <Object?>['recent', 'overdue', null],
      },
      'match_mode': <String, Object?>{
        'type': 'string',
        'enum': <String>['all', 'any'],
      },
      'scenario': <String, Object?>{'type': 'string'},
      'aspects': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
    },
    'required': <String>[
      'mode',
      'intent',
      'keywords',
      'synonyms',
      'category',
      'path_prefix',
      'time_hint',
      'match_mode',
      'scenario',
      'aspects',
    ],
  },
);

/// P3（L2 答案组织）输出 schema。
const JsonSchemaSpec p3JsonSchema = JsonSchemaSpec(
  name: 'findr_search_answer',
  schema: <String, Object?>{
    'type': 'object',
    'additionalProperties': false,
    'properties': <String, Object?>{
      'answer': <String, Object?>{'type': 'string'},
      'hit_ids': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
      'suggest': <String, Object?>{'type': 'string'},
    },
    'required': <String>['answer', 'hit_ids', 'suggest'],
  },
);

/// P4（L3 推理裁决）输出 schema。
const JsonSchemaSpec p4JsonSchema = JsonSchemaSpec(
  name: 'findr_search_advice',
  schema: <String, Object?>{
    'type': 'object',
    'additionalProperties': false,
    'properties': <String, Object?>{
      'summary': <String, Object?>{'type': 'string'},
      'picks': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{
          'type': 'object',
          'additionalProperties': false,
          'properties': <String, Object?>{
            'id': <String, Object?>{'type': 'string'},
            'why': <String, Object?>{'type': 'string'},
          },
          'required': <String>['id', 'why'],
        },
      },
      'maybe': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{
          'type': 'object',
          'additionalProperties': false,
          'properties': <String, Object?>{
            'id': <String, Object?>{'type': 'string'},
            'why': <String, Object?>{'type': 'string'},
          },
          'required': <String>['id', 'why'],
        },
      },
      'missing': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{'type': 'string'},
      },
    },
    'required': <String>['summary', 'picks', 'maybe', 'missing'],
  },
);

/// 能力探测专用的微型严格 schema（用于验证端点是否真的支持 `json_schema` / `json_object`）。
const JsonSchemaSpec probeJsonSchema = JsonSchemaSpec(
  name: 'findr_probe',
  schema: <String, Object?>{
    'type': 'object',
    'additionalProperties': false,
    'properties': <String, Object?>{
      'ok': <String, Object?>{'type': 'boolean'},
    },
    'required': <String>['ok'],
  },
);
