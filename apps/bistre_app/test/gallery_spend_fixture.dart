import 'package:bistre_app/bridge/bistre_engine.dart';

import 'support/fake_context.dart' show kTestChatModel;

/// Settled spend breakdown fixture used by the `settings-trust-capped` golden.
const EngineWalletSpendBreakdown kGalleryCappedSpendBreakdown =
    EngineWalletSpendBreakdown(
      totalRequests: 22,
      totalInputTokens: 61400,
      totalOutputTokens: 18200,
      totalCostMicros: 1420000,
      byModel: <EngineSpendBreakdownRow>[
        EngineSpendBreakdownRow(
          key: 'test-reasoning-model',
          requests: 8,
          inputTokens: 36200,
          outputTokens: 12000,
          costMicros: 980000,
        ),
        EngineSpendBreakdownRow(
          key: kTestChatModel,
          requests: 14,
          inputTokens: 25200,
          outputTokens: 6200,
          costMicros: 440000,
        ),
      ],
      byProvider: <EngineSpendBreakdownRow>[
        EngineSpendBreakdownRow(
          key: 'p-openai',
          requests: 22,
          inputTokens: 61400,
          outputTokens: 18200,
          costMicros: 1420000,
        ),
      ],
      byPurpose: <EnginePurposeUsage>[
        EnginePurposeUsage(
          purpose: EngineSpendPurpose.chat,
          requests: 19,
          inputTokens: 57200,
          outputTokens: 17000,
          costMicros: 1390000,
        ),
        EnginePurposeUsage(
          purpose: EngineSpendPurpose.title,
          requests: 3,
          inputTokens: 4200,
          outputTokens: 1200,
          costMicros: 30000,
        ),
      ],
    );
