import 'package:hoopito/core/domain/domain_enums.dart';
import 'package:hoopito/core/domain/entities/rule_template.dart';

enum DuelMode { twoPhones, singlePhone }

const duelScoreInputKey = 'scoreInput';
const duelScoreInputValue = 'duel';
const duelSelfScoreKey = 'duelSelfScore';
const duelModeKey = 'duelMode';

/// Match input metadata lives alongside the rule snapshot on disk. Reusable
/// rule templates have no knowledge of device input or player assignment.
Map<String, Object?> duelScoringFields({
  required bool isDuel,
  required bool selfScore,
  required DuelMode mode,
}) => {
  if (isDuel) duelScoreInputKey: duelScoreInputValue,
  if (selfScore) duelSelfScoreKey: true,
  // Omit the default so existing start-command fingerprints remain stable.
  if (mode == DuelMode.singlePhone) duelModeKey: mode.name,
};

bool isDuelSnapshot(Map<String, Object?> snapshot) =>
    snapshot[duelScoreInputKey] == duelScoreInputValue;

DuelMode duelModeFromSnapshot(Map<String, Object?> snapshot) =>
    snapshot[duelModeKey] == DuelMode.singlePhone.name
    ? DuelMode.singlePhone
    : DuelMode.twoPhones;

bool acceptsDuelRules(RuleTemplate rules) =>
    rules.scoringConvention == ScoringConvention.standard &&
    rules.timeLimitSeconds == null &&
    rules.foulLimit == null &&
    !rules.possessionHintEnabled &&
    rules.customEventTypes.isEmpty &&
    (rules.targetScore == null || rules.targetScore! > 0);

bool isDuelScore(EventKind kind, int points, ShotOutcome? outcome) =>
    outcome == ShotOutcome.made &&
    (kind == EventKind.freeThrow && points == 1 ||
        kind == EventKind.fieldGoal && (points == 2 || points == 3));
