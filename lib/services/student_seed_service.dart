import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../data/curriculum_data.dart';
import '../data/level_data.dart';

/// StudentSeedService
/// ------------------
/// Writes 7 sample students (Firestore documents only, NOT Firebase
/// Auth accounts) so the Admin dashboard, Analytics leaderboard and
/// Results History look populated.
///
/// REQUIREMENTS
///  - The curriculum must already be seeded/published
///    (Profile > Developer Tools > Seed Fixed Curriculum). Otherwise
///    the lessons don't exist in the app and progress percentages
///    show 0%.
///  - Firestore security rules must allow the signed-in admin to
///    write (and delete) OTHER users' documents under
///    users/{uid} and its subcollections (lessonProgress,
///    quizAttempts, appUsage, badges).
///
/// Everything is deterministic (fixed Random seeds) except that dates
/// are relative to DateTime.now(). Seeding is idempotent: existing
/// data for these 7 ids is wiped first, then rewritten with set().
class StudentSeedService {
  StudentSeedService._internal();
  static final StudentSeedService instance = StudentSeedService._internal();

  final FirebaseFirestore _fs = FirebaseFirestore.instance;

  static const int _seedBase = 20260101;
  static const List<String> _subcollections = [
    'lessonProgress',
    'quizAttempts',
    'appUsage',
    'badges',
  ];

  // Points chosen against kLevels (0, 50, 150, 300, 500, 800, 1200,
  // 1800, 2500): L1, L2, L3, L5, L6, L7, L9.
  static const List<_Profile> _profiles = [
    _Profile(
      uid: 'Xq7mK2vB9nTcL4wRz8Hd3YpJ5sAe',
      username: 'RJC',
      email: 'rjc.student@example.com',
      points: 2600,
      completion: {'GE': .95, 'PE': .90, 'SP': .80},
      skill: {'GE': .92, 'PE': .88, 'SP': .85},
      lastActiveDaysAgo: 0,
      streakLen: 12,
      spanDays: 55,
      sparseChance: .70,
      badgeCount: 3,
    ),
    _Profile(
      uid: 'p4Wd8NfG1uZr6CxQ0bVm3ThKy9Ls',
      username: 'PLI',
      email: 'pli.student@example.com',
      points: 1350,
      completion: {'GE': .90, 'PE': .75, 'SP': .35},
      skill: {'GE': .88, 'PE': .80, 'SP': .60},
      lastActiveDaysAgo: 0,
      streakLen: 5,
      spanDays: 50,
      sparseChance: .55,
      badgeCount: 2,
    ),
    _Profile(
      uid: 'Hb2tU7oPe5YjR9aSn1McK4vLgD8x',
      username: 'MFP',
      email: 'mfp.student@example.com',
      points: 860,
      completion: {'GE': .70, 'PE': .70, 'SP': .70},
      skill: {'GE': .78, 'PE': .76, 'SP': .74},
      lastActiveDaysAgo: 1,
      streakLen: 3,
      spanDays: 45,
      sparseChance: .50,
      badgeCount: 1,
    ),
    _Profile(
      uid: 'wZ6qE3rNy0FhT8kXc2VdB5mJuA1P',
      username: 'JRDP',
      email: 'jrdp.student@example.com',
      points: 520,
      completion: {'GE': .50, 'PE': .60, 'SP': .20},
      skill: {'GE': .70, 'PE': .72, 'SP': .55},
      lastActiveDaysAgo: 2,
      streakLen: 2,
      spanDays: 40,
      sparseChance: .40,
      badgeCount: 0,
    ),
    _Profile(
      uid: 'Gm9sC4xLa7QpW2eRb6NvY1ztKh3D',
      username: 'AJH',
      email: 'ajh.student@example.com',
      points: 220,
      completion: {'GE': .35, 'PE': .20, 'SP': .10},
      skill: {'GE': .62, 'PE': .60, 'SP': .50},
      lastActiveDaysAgo: 9,
      streakLen: 2,
      spanDays: 35,
      sparseChance: .35,
      badgeCount: 0,
    ),
    _Profile(
      uid: 'tR5yH1dVn8ZkJ3bMw0SxF6uQeP2a',
      username: 'JMA',
      email: 'jma.student@example.com',
      points: 90,
      completion: {'GE': .20, 'PE': .10, 'SP': .05},
      skill: {'GE': .55, 'PE': .50, 'SP': .45},
      lastActiveDaysAgo: 21,
      streakLen: 1,
      spanDays: 40,
      sparseChance: .30,
      badgeCount: 0,
    ),
    _Profile(
      uid: 'Ue8LcB3gXo4NzT7vKq1RyD9mWh5s',
      username: 'KJB',
      email: 'kjb.student@example.com',
      points: 25,
      completion: {'GE': .05, 'PE': 0, 'SP': 0},
      skill: {'GE': .60, 'PE': .50, 'SP': .50},
      lastActiveDaysAgo: 0,
      streakLen: 1,
      spanDays: 3,
      sparseChance: 0,
      badgeCount: 0,
    ),
  ];

  // =================================================================
  // PUBLIC
  // =================================================================

  Future<void> seedStudents() async {
    final now = DateTime.now();

    // Wipe old subcollection docs first so re-seeding on a later day
    // doesn't leave stale date-keyed docs behind.
    await _deleteStudentData(includeUserDocs: false);

    final out = _Batcher(_fs);
    for (var i = 0; i < _profiles.length; i++) {
      await _seedOne(out, _profiles[i], now, Random(_seedBase + i));
      debugPrint('StudentSeedService: queued ${_profiles[i].username} '
          '(Lv. ${levelForPoints(_profiles[i].points).number})');
    }
    await out.commit();
    debugPrint('StudentSeedService: seeded ${_profiles.length} students.');
  }

  /// Deletes exactly the seeded student ids and their subcollections.
  Future<void> clearStudents() async {
    await _deleteStudentData(includeUserDocs: true);
    debugPrint('StudentSeedService: cleared ${_profiles.length} students.');
  }

  int get studentCount => _profiles.length;

  // =================================================================
  // INTERNALS
  // =================================================================

  Future<void> _deleteStudentData({required bool includeUserDocs}) async {
    final out = _Batcher(_fs);
    for (final p in _profiles) {
      final userRef = _fs.collection('users').doc(p.uid);
      for (final sub in _subcollections) {
        final snap = await userRef.collection(sub).get();
        for (final doc in snap.docs) {
          await out.delete(doc.reference);
        }
      }
      if (includeUserDocs) await out.delete(userRef);
    }
    await out.commit();
  }

  static String _autoId(Random r) {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(20, (_) => chars[r.nextInt(chars.length)]).join();
  }

  static String _dayKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  /// A time on the day [daysAgo] days before [now] (never in the future).
  static DateTime _at(DateTime now, int daysAgo, Random r) {
    final t = DateTime(
        now.year, now.month, now.day - daysAgo, 8 + r.nextInt(14), r.nextInt(60));
    return t.isAfter(now) ? now : t;
  }

  static int _score(Random r, int total, double skill, {double spread = .15}) {
    final v = total * (skill + (r.nextDouble() * 2 - 1) * spread);
    return v.round().clamp(0, total).toInt();
  }

  /// Days (as "days ago") the student opened the app, OLDEST first.
  static List<int> _activeDays(_Profile p, Random r) {
    final days = <int>{};
    for (var d = p.lastActiveDaysAgo;
        d < p.lastActiveDaysAgo + p.streakLen;
        d++) {
      days.add(d);
    }
    // One missed day breaks the streak, then sparse earlier usage.
    final gapDay = p.lastActiveDaysAgo + p.streakLen;
    for (var d = gapDay + 1; d <= p.spanDays; d++) {
      if (r.nextDouble() < p.sparseChance) days.add(d);
    }
    final list = days.toList()..sort((a, b) => b.compareTo(a));
    return list;
  }

  Future<void> _seedOne(
      _Batcher out, _Profile p, DateTime now, Random rng) async {
    final userRef = _fs.collection('users').doc(p.uid);
    final attemptsCol = userRef.collection('quizAttempts');

    await out.set(userRef, {
      'username': p.username,
      'email': p.email,
      'points': p.points,
      'createdAt': Timestamp.fromDate(_at(now, p.spanDays + 1, rng)),
    });

    // ---- appUsage ----
    final active = _activeDays(p, rng); // oldest -> newest
    for (final d in active) {
      final when = _at(now, d, rng);
      await out.set(userRef.collection('appUsage').doc(_dayKey(when)),
          {'openedAt': when.toIso8601String()});
    }
    DateTime dateAt(int idx) => _at(now, active[idx], rng);
    final newestIdx = active.length - 1;

    Future<void> attempt({
      required String subjectId,
      String? lessonId,
      required String quizType,
      required int score,
      required int total,
      required DateTime when,
    }) {
      return out.set(attemptsCol.doc(_autoId(rng)), {
        'subjectId': subjectId,
        'lessonId': lessonId,
        'quizType': quizType,
        'score': score,
        'totalItems': total,
        'dateTaken': when.toIso8601String(),
      });
    }

    // ---- which lessons are completed ----
    final completed = <({String cat, String subjectId, String lessonId})>[];
    final openedOnly = <({String cat, String subjectId, String lessonId})>[];
    for (final category in kFixedCurriculum) {
      final all = <({String cat, String subjectId, String lessonId})>[];
      for (var s = 0; s < category.subjects.length; s++) {
        final sid = curriculumSubjectId(category.code, s);
        for (var c = 0; c < category.subjects[s].competencies.length; c++) {
          all.add((
            cat: category.code,
            subjectId: sid,
            lessonId: curriculumLessonId(sid, c)
          ));
        }
      }
      final n = (all.length * (p.completion[category.code] ?? 0)).round();
      completed.addAll(all.take(n));
      if (n > 0 && n < all.length) openedOnly.add(all[n]);
    }

    final doneBySubject = <String, int>{};
    final lastDateBySubject = <String, DateTime>{};

    for (var k = 0; k < completed.length; k++) {
      final l = completed[k];
      final idx = completed.length <= 1
          ? newestIdx
          : ((k / (completed.length - 1)) * newestIdx).round();
      final doneAt = dateAt(idx);
      final skill = p.skill[l.cat] ?? .6;

      await out.set(userRef.collection('lessonProgress').doc(l.lessonId), {
        'subjectId': l.subjectId,
        'isCompleted': true,
        'lastOpenedAt': doneAt.toIso8601String(),
        'completedAt': doneAt.toIso8601String(),
      });

      // Competency quiz: the last attempt always passes (>= 4/5), and
      // earlier attempts score lower, so results improve over time.
      final raw = _score(rng, 5, skill);
      final scores = <int>[];
      if (raw >= 4) {
        if (rng.nextDouble() < .3) scores.add(max(0, raw - 1 - rng.nextInt(2)));
        scores.add(raw);
      } else {
        scores
          ..add(raw)
          ..add(min(5, 4 + rng.nextInt(2)));
      }
      for (var i = 0; i < scores.length; i++) {
        var when = doneAt.subtract(Duration(minutes: 45 * (scores.length - 1 - i)));
        if (when.isAfter(now)) when = now;
        await attempt(
          subjectId: l.subjectId,
          lessonId: l.lessonId,
          quizType: 'competency',
          score: scores[i],
          total: 5,
          when: when,
        );
      }

      doneBySubject[l.subjectId] = (doneBySubject[l.subjectId] ?? 0) + 1;
      lastDateBySubject[l.subjectId] = doneAt;
    }

    // Opened but not finished (with one failed try) -> feeds the
    // weak-area quests on Home.
    for (final l in openedOnly) {
      final when = dateAt(newestIdx);
      await out.set(userRef.collection('lessonProgress').doc(l.lessonId), {
        'subjectId': l.subjectId,
        'isCompleted': false,
        'lastOpenedAt': when.toIso8601String(),
      });
      final failScore = min(3, _score(rng, 5, (p.skill[l.cat] ?? .6) - .15));
      await attempt(
        subjectId: l.subjectId,
        lessonId: l.lessonId,
        quizType: 'competency',
        score: failScore,
        total: 5,
        when: when,
      );
    }

    // ---- topic quizzes + badges ----
    final mastered = <({String subjectId, String name, double pct, DateTime at})>[];
    for (final category in kFixedCurriculum) {
      for (var s = 0; s < category.subjects.length; s++) {
        final subject = category.subjects[s];
        final sid = curriculumSubjectId(category.code, s);
        if ((doneBySubject[sid] ?? 0) != subject.competencies.length) continue;

        final skill = p.skill[category.code] ?? .6;
        final base = lastDateBySubject[sid]!.add(const Duration(hours: 1));
        final at = base.isAfter(now) ? now : base;
        final finalScore = _score(rng, 15, skill, spread: .1);

        if (rng.nextDouble() < .4) {
          await attempt(
            subjectId: sid,
            quizType: 'topic',
            score: max(0, finalScore - 1 - rng.nextInt(3)),
            total: 15,
            when: at.subtract(const Duration(hours: 2)),
          );
        }
        await attempt(
            subjectId: sid,
            quizType: 'topic',
            score: finalScore,
            total: 15,
            when: at);
        mastered.add((
          subjectId: sid,
          name: subject.name,
          pct: max(75.0, finalScore / 15 * 100),
          at: at
        ));
      }
    }

    // ---- subject exams (150 items, subjectId = category code) ----
    for (final category in kFixedCurriculum) {
      if ((p.completion[category.code] ?? 0) < .6) continue;
      final skill = p.skill[category.code] ?? .6;
      final first = _score(rng, 150, skill - .08, spread: .05);
      final second = min(150, first + 3 + rng.nextInt(7));
      await attempt(
        subjectId: category.code,
        quizType: 'subject_exam',
        score: first,
        total: 150,
        when: dateAt((newestIdx * .5).floor()),
      );
      await attempt(
        subjectId: category.code,
        quizType: 'subject_exam',
        score: second,
        total: 150,
        when: dateAt(newestIdx),
      );
    }

    // ---- mock exam (450 items) ----
    final minCompletion = p.completion.values.reduce(min);
    if (minCompletion >= .7) {
      final avgSkill = p.skill.values.reduce((a, b) => a + b) / p.skill.length;
      await attempt(
        subjectId: 'ALL',
        quizType: 'mock_exam',
        score: _score(rng, 450, avgSkill - .1, spread: .04),
        total: 450,
        when: dateAt(newestIdx),
      );
    }

    // ---- badges (top students only) ----
    for (final m in mastered.take(p.badgeCount)) {
      await out.set(userRef.collection('badges').doc('topic_mastery_${m.subjectId}'), {
        'label': '${m.name} Mastery',
        'assetPath': null,
        'type': 'topic_mastery',
        'subjectId': m.subjectId,
        'scorePercent': m.pct,
        'earnedAt': Timestamp.fromDate(m.at),
      });
    }
  }
}

class _Profile {
  final String uid;
  final String username;
  final String email;
  final int points;
  final Map<String, double> completion; // fraction of lessons done per category
  final Map<String, double> skill; // typical score fraction per category
  final int lastActiveDaysAgo;
  final int streakLen;
  final int spanDays;
  final double sparseChance;
  final int badgeCount;

  const _Profile({
    required this.uid,
    required this.username,
    required this.email,
    required this.points,
    required this.completion,
    required this.skill,
    required this.lastActiveDaysAgo,
    required this.streakLen,
    required this.spanDays,
    required this.sparseChance,
    required this.badgeCount,
  });
}

/// Collects writes and commits every 400 operations (Firestore's
/// batch limit is 500).
class _Batcher {
  _Batcher(this._fs) : _batch = _fs.batch();

  static const int _max = 400;
  final FirebaseFirestore _fs;
  WriteBatch _batch;
  int _ops = 0;

  Future<void> set(DocumentReference<Map<String, dynamic>> ref,
      Map<String, dynamic> data) async {
    _batch.set(ref, data);
    await _tick();
  }

  Future<void> delete(DocumentReference<Object?> ref) async {
    _batch.delete(ref);
    await _tick();
  }

  Future<void> _tick() async {
    if (++_ops >= _max) await commit();
  }

  Future<void> commit() async {
    if (_ops == 0) return;
    await _batch.commit();
    _batch = _fs.batch();
    _ops = 0;
  }
}
