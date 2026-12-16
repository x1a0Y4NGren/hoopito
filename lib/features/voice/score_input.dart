/// Ephemeral for one trip from pregame to scoring, never part of the rules.
enum ScoreInputMode { screen, voice }

enum VoiceInput { auto, headset, phone }

class ScoreInput {
  const ScoreInput.screen()
    : mode = ScoreInputMode.screen,
      microphone = VoiceInput.auto;

  const ScoreInput.voice([this.microphone = VoiceInput.auto])
    : mode = ScoreInputMode.voice;

  final ScoreInputMode mode;
  final VoiceInput microphone;
}
