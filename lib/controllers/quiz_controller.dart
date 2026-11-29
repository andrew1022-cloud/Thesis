import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../data/assessment_config.dart';
import '../data/curriculum_data.dart';
import '../services/achievement_service.dart';
import '../services/local_db_service.dart';
import '../services/points_service.dart';
import '../services/quiz_builder.dart';
import '../services/score_comparison_service.dart';
import '../services/weak_area_quest_db.dart';

/// Which assessment is being taken.
enum QuizMode {
  /// 5 questions from one competency (lesson). Passing marks it complete.
  competency,

  /// 15 questions across every competency of one topic (subject).
  topic,

  /// 150 questions across one category (GE / PE / SP), weighted by
  /// [kExamBlueprint].
  subjectExam,

  /// 450 questions across all three categories.
  mockExam,
}

/// A single quiz question plus its options, in a form the UI can
/// render without touching raw Firestore/SQLite field names.
class QuizQuestionData {
  final String id;
  final String questionText;
  final String optionA;
  final String optionB;
  final String optionC;
  final String optionD;
  final String correctOption; // 'A' | 'B' | 'C' | 'D'
  final String? explanation;

  QuizQuestionData({
    required this.id,
    required this.questionText,
    required this.optionA,
    required this.optionB,
    required this.optionC,
    required this.optionD,
    required this.correctOption,
    this.explanation,
  });

  factory QuizQuestionData.fromRow(Map<String, dynamic> row) {
    return QuizQuestionData(
      id: row['id'] as String,
      questionText: row['questionText'] as String,
      optionA: row['optionA'] as String,
      optionB: row['optionB'] as String,
      optionC: row['optionC'] as String,
      optionD: row['optionD'] as String,
      correctOption: (row['correctOption'] as String).toUpperCase(),
      explanation: row['explanation'] as String?,
    );
  }
}

/// Randomly re-assigns which option letter (A/B/C/D) each answer text
/// sits under, so — for example — a choice stored as "optionC" in the
/// CSV bank might display as "A" this time and "D" next time. Works on
/// the raw row (before [QuizQuestionData.fromRow]) so it applies no
/// matter which mode/pool the question came from.
///
/// Shuffles indices rather than the option texts themselves, so
/// duplicate option text doesn't break which one is marked correct.
QuestionRow _shuffleOptionPositions(QuestionRow row, Random rng) {
  const letters = ['A', 'B', 'C', 'D'];
  final originalTexts = [
    row['optionA'],
    row['optionB'],
    row['optionC'],
    row['optionD'],
  ];

  final correctLetter = (row['correctOption'] as String).toUpperCase();
  final correctIndex = letters.indexOf(correctLetter);
  // Malformed/unrecognized correctOption — leave the row untouched
  // rather than risk losing track of the right answer.
  if (correctIndex == -1) return row;

  final newOrder = List<int>.generate(letters.length, (i) => i)..shuffle(rng);

  final shuffledRow = Map<String, dynamic>.from(row);
  for (var i = 0; i < letters.length; i++) {
    shuffledRow['option${letters[i]}'] = originalTexts[newOrder[i]];
  }
  shuffledRow['correctOption'] = letters[newOrder.indexOf(correctIndex)];
  return shuffledRow;
}

/// Holds all state for the Quiz screen. Required fields per [mode]:
/// - competency  → [subjectId] + [lessonId]
/// - topic       → [subjectId]
/// - subjectExam → [categoryCode] ('GE' | 'PE' | 'SP')
/// - mockExam    → nothing extra
///
/// Every call to [loadQuiz] (including "Retake") draws a fresh random
/// set of questions, in a fresh random order, with each question's
/// answer choices shuffled into fresh random positions.
///
/// Timing: every assessment has ONE countdown for the whole attempt
/// (see [timeLimitSeconds]). When it reaches zero the quiz is
/// submitted automatically and unanswered questions count as wrong.
class QuizController extends ChangeNotifier {
  final LocalDbService _db = LocalDbService.instance;
  final Random _rng = Random();

  final QuizMode mode;
  final String uid;
  final String? subjectId;
  final String? lessonId;
  final String? categoryCode;

  QuizController({
    required this.mode,
    required this.uid,
    this.subjectId,
    this.lessonId,
    this.categoryCode,
  })  : assert(mode != QuizMode.competency ||
            (subjectId != null && lessonId != null)),
        assert(mode != QuizMode.topic || subjectId != null),
        assert(mode != QuizMode.subjectExam || categoryCode != null);

  /// Percentage of correct answers needed to mark a lesson complete
  /// via its competency quiz. Only applies to [QuizMode.competency].
  static const int passingPercent = 70;

  /// Every assessment uses ONE countdown for the whole attempt (no
  /// per-question timer). Students can move freely between questions;
  /// when time runs out the quiz is submitted automatically and
  /// unanswered questions count as wrong.
  static const int competencyMinutes = 5;
  static const int topicMinutes = 15;
  static const int subjectExamMinutes = 210;
  static const int mockExamMinutes = 510;

  /// Kept for API compatibility: every assessment has an overall timer.
  bool get hasOverallTimer => true;

  /// Starting value of the countdown, in seconds.
  int get timeLimitSeconds => switch (mode) {
        QuizMode.competency => competencyMinutes * 60,
        QuizMode.topic => topicMinutes * 60,
        QuizMode.subjectExam => subjectExamMinutes * 60,
        QuizMode.mockExam => mockExamMinutes * 60,
      };

  /// The countdown turns red at or below this many seconds.
  int get lowTimeThresholdSeconds => switch (mode) {
        QuizMode.competency => 60,
        QuizMode.topic => 120,
        QuizMode.subjectExam => 600,
        QuizMode.mockExam => 600,
      };

  bool isLoading = true;
  List<QuizQuestionData> questions = [];

  int currentIndex = 0;
  final Map<String, String> selectedAnswers = {}; // questionId -> letter

  bool isSubmitted = false;
  bool isSubmitting = false;
  int score = 0;

  /// Comparison of this attempt against earlier attempts of the same
  /// quiz. Set in [submitQuiz]; null until then (or if it failed).
  ScoreComparison? comparison;

  /// Best percentage (0–100) the user has scored on earlier attempts of
  /// this same quiz — the "score to beat" on a retake. Null on a first
  /// attempt. Refreshed by every [loadQuiz], so after a retake it
  /// already includes the attempt just finished.
  int? scoreToBeat;

  /// Points awarded for the attempt just submitted (quiz + first-time
  /// lesson completion + any badge bonus). 0 until submitted.
  int pointsEarned = 0;

  /// Weak-area quest points included in [pointsEarned] (0 if none).
  int questBonus = 0;

  /// Label of a badge unlocked by this submission, if any.
  String? newBadgeLabel;

  Timer? _questionTimer;
  int secondsRemaining = 0;

  /// Wall-clock moment the current countdown hits zero. Using a
  /// deadline (instead of just decrementing a counter) keeps a long
  /// exam accurate even if the app is backgrounded for a while.
  DateTime? _deadline;

  bool _disposed = false;

  // Only try to pull a missing question bank from Firestore once per
  // screen visit, so "Retake" on a genuinely small bank doesn't hit
  // the network every time.
  bool _triedSync = false;

  bool get isCompetencyQuiz => mode == QuizMode.competency;

  /// How many questions this assessment is supposed to have.
  int get requestedCount => switch (mode) {
        QuizMode.competency => kCompetencyQuizCount,
        QuizMode.topic => kTopicQuizCount,
        QuizMode.subjectExam => kSubjectExamCount,
        QuizMode.mockExam => kMockExamCount,
      };

  /// True when the question bank is too small to fill the quiz.
  bool get isShort =>
      questions.isNotEmpty && questions.length < requestedCount;

  String get quizType => switch (mode) {
        QuizMode.competency => 'competency',
        QuizMode.topic => 'topic',
        QuizMode.subjectExam => 'subject_exam',
        QuizMode.mockExam => 'mock_exam',
      };

  bool get canGoNext => currentIndex < questions.length - 1;
  bool get canGoPrevious => currentIndex > 0;
  bool get isLastQuestion => currentIndex == questions.length - 1;
  bool get hasAnsweredCurrent =>
      questions.isNotEmpty &&
      selectedAnswers.containsKey(questions[currentIndex].id);
  bool get allAnswered =>
      questions.isNotEmpty &&
      questions.every((q) => selectedAnswers.containsKey(q.id));
  bool get passed => questions.isEmpty
      ? false
      : (score / questions.length * 100) >= passingPercent;

  Future<void> loadQuiz() async {
    isLoading = true;
    notifyListeners();

    var rows = await _buildQuestionSet();

    // Fresh install / new device: the bank may simply not be synced
    // yet. Try once, then rebuild.
    if (rows.length < requestedCount && !_triedSync) {
      _triedSync = true;
      try {
        await _syncQuestionBank();
      } catch (e) {
        debugPrint('QuizController: sync failed: $e');
      }
      rows = await _buildQuestionSet();
    }

    // Randomize which letter (A/B/C/D) each option displays under,
    // per question, per attempt — independent of the question order
    // itself (which QuizBuilder already randomizes).
    questions = rows
        .map((r) => QuizQuestionData.fromRow(_shuffleOptionPositions(r, _rng)))
        .toList();
    currentIndex = 0;
    selectedAnswers.clear();
    isSubmitted = false;
    score = 0;
    comparison = null;
    questBonus = 0;
    scoreToBeat = await _loadScoreToBeat();

    isLoading = false;
    if (questions.isNotEmpty) {
      _startQuestionTimer();
    } else {
      _cancelTimer();
    }
    notifyListeners();
  }

  /// Highest percentage across every earlier attempt of this quiz, or
  /// null if there are none (or the lookup fails).
  Future<int?> _loadScoreToBeat() async {
    try {
      final previous = await _db.getPreviousAttemptsForComparison(
        uid: uid,
        quizType: quizType,
        // Subject exams store their category code in subjectId.
        subjectId: subjectId ?? categoryCode,
        lessonId: lessonId,
        limit: 1000,
      );
      int? best;
      for (final r in previous) {
        final total = (r['totalItems'] as int?) ?? 0;
        if (total <= 0) continue;
        final pct = (((r['score'] as int?) ?? 0) / total * 100).round();
        if (best == null || pct > best) best = pct;
      }
      return best;
    } catch (e) {
      debugPrint('QuizController: score-to-beat lookup failed: $e');
      return null;
    }
  }

  // ---------------------------------------------------------------
  // Timer
  // ---------------------------------------------------------------

  void _cancelTimer() {
    _questionTimer?.cancel();
    _questionTimer = null;
  }

  /// Starts the countdown at its full value: per question for
  /// competency/topic quizzes, or once for the whole exam.
  void _startQuestionTimer() {
    _cancelTimer();
    if (questions.isEmpty || isSubmitted) return;

    secondsRemaining = timeLimitSeconds;
    _deadline = DateTime.now().add(Duration(seconds: timeLimitSeconds));
    _questionTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final leftMs = _deadline!.difference(DateTime.now()).inMilliseconds;
      if (leftMs <= 0) {
        timer.cancel();
        _questionTimer = null;
        secondsRemaining = 0;
        notifyListeners();
        _handleTimeUp();
      } else {
        secondsRemaining = (leftMs / 1000).ceil();
        notifyListeners();
      }
    });
  }

  /// Time's up: submit whatever has been answered so far.
  void _handleTimeUp() {
    if (isSubmitted) return;
    submitQuiz();
  }

  // ---------------------------------------------------------------
  // Question selection
  // ---------------------------------------------------------------

  Future<List<Map<String, dynamic>>> _buildQuestionSet() async {
    switch (mode) {
      case QuizMode.competency:
        final pool = await _db.getQuizQuestions(lessonId!);
        return QuizBuilder.pickByDifficulty(pool, kCompetencyQuizCount);

      case QuizMode.topic:
        // Spread the 15 questions evenly over the topic's competencies.
        final rows = await _db.getQuizQuestionsForSubject(subjectId!);
        final byLesson = <String, List<Map<String, dynamic>>>{};
        for (final row in rows) {
          byLesson.putIfAbsent(row['lessonId'] as String, () => []).add(row);
        }
        return QuizBuilder.buildWeighted(
          kTopicQuizCount,
          [for (final qs in byLesson.values) WeightedPool(1, qs)],
        );

      case QuizMode.subjectExam:
        return _buildCategoryExam(categoryCode!, kSubjectExamCount);

      case QuizMode.mockExam:
        // Categories stay in order (GE → PE → SP); questions are
        // shuffled within each one.
        final all = <Map<String, dynamic>>[];
        for (final entry in kMockExamCategoryCounts.entries) {
          all.addAll(await _buildCategoryExam(entry.key, entry.value));
        }
        return all;
    }
  }

  /// Builds one category's exam from [kExamBlueprint]. Subjects that
  /// share a blueprint line split its percentage evenly.
  Future<List<Map<String, dynamic>>> _buildCategoryExam(
      String code, int total) async {
    final blueprint = kExamBlueprint[code] ?? const <ExamGroup>[];

    final subjectIds = <String>{
      for (final group in blueprint)
        for (final index in group.subjectIndices)
          curriculumSubjectId(code, index),
    };
    final bySubject = await _db.getQuizQuestionsGroupedBySubject(subjectIds);

    final slots = <WeightedPool>[];
    for (final group in blueprint) {
      final weightEach = group.percent / group.subjectIndices.length;
      for (final index in group.subjectIndices) {
        slots.add(WeightedPool(
          weightEach,
          bySubject[curriculumSubjectId(code, index)] ?? const [],
        ));
      }
    }
    return QuizBuilder.buildWeighted(total, slots);
  }

  Future<void> _syncQuestionBank() async {
    switch (mode) {
      case QuizMode.competency:
        await _db.syncQuizForLesson(subjectId!, lessonId!);
      case QuizMode.topic:
        final lessons = await _db.syncLessonsForSubject(subjectId!);
        for (final lesson in lessons) {
          await _db.syncQuizForLesson(subjectId!, lesson['id'] as String);
        }
      case QuizMode.subjectExam:
      case QuizMode.mockExam:
        await _db.syncAll();
    }
  }

  // ---------------------------------------------------------------
  // Answering
  // ---------------------------------------------------------------

  void selectAnswer(String letter) {
    if (isSubmitted || questions.isEmpty) return;
    selectedAnswers[questions[currentIndex].id] = letter;
    notifyListeners();
  }

  void nextQuestion() {
    if (!canGoNext) return;
    currentIndex++;
    notifyListeners();
  }

  void previousQuestion() {
    if (!canGoPrevious) return;
    currentIndex--;
    notifyListeners();
  }

  /// Grades the quiz, saves the attempt, and — for a competency quiz
  /// that passes — marks that lesson complete. Returns true if the
  /// lesson's completion status changed, so the caller can signal
  /// screens behind it to refresh.
  Future<bool> submitQuiz() async {
    if (questions.isEmpty || isSubmitting) return false;

    _cancelTimer();
    isSubmitting = true;
    notifyListeners();

    score = questions
        .where((q) => selectedAnswers[q.id] == q.correctOption)
        .length;

    // Subject exams have no subjectId, so store the category code
    // there. That lets each category's exam (GE/PE/SP) be compared
    // separately from the others.
    final attemptSubjectId = subjectId ?? categoryCode;

    // Fetch earlier attempts BEFORE inserting this one, so the
    // current attempt isn't compared against itself.
    var previous = <Map<String, dynamic>>[];
    try {
      previous = await _db.getPreviousAttemptsForComparison(
        uid: uid,
        quizType: quizType,
        subjectId: attemptSubjectId,
        lessonId: lessonId,
      );
      comparison = ScoreComparison.from(
        score: score,
        total: questions.length,
        previous: previous,
      );
    } catch (e) {
      debugPrint('QuizController: score comparison failed: $e');
    }

    // Weak-area quest bonus: a retake of one of the user's weakest
    // competencies that reaches the target score. Checked BEFORE the
    // attempt is inserted so this week's earlier attempts are what count.
    questBonus = 0;
    if (isCompetencyQuiz) {
      try {
        questBonus = await _db.weakAreaQuestBonus(
          uid: uid,
          lessonId: lessonId!,
          score: score,
          total: questions.length,
        );
      } catch (e) {
        debugPrint('QuizController: quest check failed: $e');
      }
    }

    try {
      await _db.insertQuizAttempt(
        uid: uid,
        subjectId: attemptSubjectId,
        lessonId: lessonId,
        quizType: quizType,
        score: score,
        totalItems: questions.length,
      );
    } catch (e) {
      debugPrint('QuizController: saving attempt failed: $e');
    }

    var earned = PointsService.quizPointsToAward(
      quizType: quizType,
      score: score,
      total: questions.length,
      previous: previous,
    );

    earned += questBonus;

    var lessonNewlyCompleted = false;
    if (isCompetencyQuiz && passed) {
      final alreadyDone =
          (await _db.getCompletedLessonIdsForSubject(uid, subjectId!))
              .contains(lessonId);
      if (!alreadyDone) earned += PointsService.lessonCompletePoints;
      try {
        await _db.markLessonCompleted(
          uid: uid,
          subjectId: subjectId!,
          lessonId: lessonId!,
        );
        lessonNewlyCompleted = true;
      } catch (e) {
        debugPrint('QuizController: marking lesson complete failed: $e');
      }
    }

    // A passing Topic Quiz (this mode) combined with every competency
    // in the subject already being complete earns a Topic Mastery
    // badge — AchievementService checks both conditions and is a
    // no-op if the badge was already awarded. See AchievementService
    // for the exact threshold and what gets written/notified.
    if (mode == QuizMode.topic && subjectId != null) {
      final scorePercent =
          questions.isEmpty ? 0.0 : (score / questions.length) * 100;
      try {
        newBadgeLabel =
            await AchievementService.instance.checkAndAwardTopicMastery(
          uid: uid,
          subjectId: subjectId!,
          scorePercent: scorePercent,
        );
        if (newBadgeLabel != null) earned += PointsService.topicMasteryBonus;
      } catch (e) {
        debugPrint('QuizController: achievement check failed: $e');
      }
    }

    // The topic-mastery bonus is awarded inside AchievementService;
    // only quiz + lesson points are awarded here.
    final bonus = newBadgeLabel != null ? PointsService.topicMasteryBonus : 0;
    PointsService.instance.award(uid, earned - bonus);
    pointsEarned = earned;

    isSubmitting = false;
    isSubmitted = true;
    notifyListeners();
    return lessonNewlyCompleted;
  }

  // The screen can be popped while a timer tick is still pending;
  // don't notify (or keep ticking) a disposed controller.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelTimer();
    super.dispose();
  }
}
