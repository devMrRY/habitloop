# User stories: Recommendations (recommendation-service)

Source: docs/PLAN.md

These stories cover `recommendation-service`. It suggests better timing and frequency for habits, suggests interests, and lets the user apply a suggestion. They belong to build phase 6 (Analytics & recommendations), with the `/recommendations` page in phase 4.

Recommendations belong to the user and are stored in DynamoDB.

## US-REC-01: Collect logging times from activity logs

**Description**
As the recommendation service, I want to receive each activity log as it happens, so that I know when users actually do their habits.

**Acceptance criteria**
1. `recommendation-service` consumes `activity.logged` from the `habitloop` EventBridge bus. Analytics doesn't consume it.
2. It uses all of a user's logs, including logs for paused, archived and challenge habits.
3. The event payload is validated with the shared Joi event schema from `packages/common`.

**Plan reference:** §1 Habits (Every activity log belongs to a habit), §1 Analytics, §4 Services, §5 Integration event pipeline, §6 Validation (Joi)

## US-REC-02: React to analytics updates

**Description**
As the recommendation service, I want to receive each user's batched analytics update, so that suggestions follow the user's latest consistency.

**Acceptance criteria**
1. `recommendation-service` consumes `analytics.updated`, which arrives at most once per user every 5 minutes.
2. It uses the event's per-habit data: `categoryInterestId`, `source`, `currentStreak`, `longestStreak`, `streakUnit`, `weekRate` and `trend`.
3. Anything else it needs comes over REST from the owning service, with a Redis cache in between.
4. The event payload is validated with the shared Joi event schema from `packages/common`.

**Plan reference:** §1 Analytics (`analytics.updated`), §4 Services, §5 Integration event pipeline

## US-REC-03: Suggest a better time for a habit

**Description**
As a user, I want HabitLoop to suggest a better time for a habit, based on when I actually log it, so that my habit's start time matches my routine.

**Acceptance criteria**
1. Timing suggestions are based on the times in the user's `activity.logged` events for that habit. Partner (wearable) logs count, as well as manual ones.
2. Only logs from the last 1 month are used. Older logs are ignored.
3. Within that window, a suggestion is made only once the habit has at least 15 logs. A habit logged once a day (`times_per_day = 1`) needs logs on at least 7 days.
4. The habit's usual time is the median of the log times in the window.
5. A suggestion is made only when the median differs from `preferred_time` by more than 20%. Otherwise no suggestion is made.
6. The suggested time is the median rounded to the nearest 15 minutes.
7. A habit without a `preferred_time` gets no timing suggestion.
8. A timing suggestion proposes a new `preferred_time`, the habit's start time of day.
9. Times are UTC.
10. No timing suggestion is made for a challenge habit, because challenge habits are uneditable by the participant.
11. `recommendation-service` stores the suggestion in DynamoDB (`PK = USER#<userId>`, `SK = REC#<createdAt>#<id>`) and emits `recommendation.created`.

**Plan reference:** §1 Habits (Preferred time, Joining a challenge), §1 Recommendations, §3 DynamoDB, §4 Services

## US-REC-04: Suggest a better frequency for a habit

**Description**
As a user, I want HabitLoop to suggest a schedule change for a habit, based on how consistently I keep it, so that my schedule is realistic.

**Acceptance criteria**
1. Frequency suggestions are based on the user's analytics for that habit (`weekRate`, `trend` and streaks).
2. A frequency suggestion proposes a new schedule for the habit, using the schedule options in `activities.schedules`.
3. No frequency suggestion is made for a challenge habit, because challenge habits are uneditable by the participant.
4. `recommendation-service` stores the suggestion in DynamoDB and emits `recommendation.created`.

**Plan reference:** §1 Habits (Schedule changes, Joining a challenge), §3 DynamoDB, §4 Services

## US-REC-05: Suggest interests

**Description**
As a user, I want HabitLoop to suggest interests for me, so that I see platform challenges and tenants that match what I do.

**Acceptance criteria**
1. Interest suggestions come from the interests catalog. Users can't create their own interests.
2. `recommendation-service` stores the suggestion in DynamoDB and emits `recommendation.created`.

**Plan reference:** §1 Interests (Later changes), §1 Challenge scopes, §1 Tenants (Tenant directory), §3 DynamoDB, §4 Services

## US-REC-06: See my recommendations

**Description**
As a user, I want a recommendations page that shows my suggestions, so that I can see them and act on them.

**Acceptance criteria**
1. The `/recommendations` route shows the user's timing, frequency and interest suggestions.
2. A user sees only their own recommendations. The service reads the user from `req.ctx.userId`, never from the request.

**Plan reference:** §4 Services, §8 Frontend, §2 Service trust

## US-REC-07: Apply a recommendation

**Description**
As a user, I want to apply a suggestion with one action, so that I don't have to change the habit or my interests by hand.

**Acceptance criteria**
1. The recommendations page has an "Apply" form action for each suggestion.
2. Applying a timing suggestion changes the habit's `preferred_time` in `activity-service`.
3. Applying a frequency suggestion changes the habit's schedule in `activity-service`. The change applies immediately, from today, like any schedule change.
4. Applying an interest suggestion adds the interest in `user-service`, which emits `user.interests.updated`.
5. A user can apply only their own recommendations.
6. The request body is validated with a Joi schema in `recommendation-service`.

**Plan reference:** §1 Habits (Schedule changes), §1 Interests (Later changes), §4 Services, §6 Validation (Joi), §8 Frontend (Form actions)

## US-REC-08: Suggest a lower goal when I keep falling short

**Description**
As a user, I want HabitLoop to suggest a lower daily goal when I keep missing mine, so that my goal matches what I can actually do.

**Acceptance criteria**
1. `recommendation-service` runs a daily job that checks each habit's latest 7 days, or its latest 15 logs.
2. If the habit's goal is being met in that period, no suggestion is made.
3. If it isn't being met, the service suggests a lower goal based on what the user actually achieved. For example, a user with a 60-minute daily running goal who runs about 40 minutes a day is offered 45 minutes.
4. The service never suggests a higher goal. Raising the goal is the user's responsibility.
5. After a goal is lowered, the job keeps checking daily. If the user falls short of the new goal, it suggests again.
6. No goal suggestion is made for a challenge habit, because challenge habits are uneditable by the participant.
7. Applying the suggestion changes the habit's goal in `activity-service`. The change applies immediately, from today, like any schedule change.
8. `recommendation-service` stores the suggestion in DynamoDB and emits `recommendation.created`.

**Plan reference:** §1 Recommendations (Goal suggestions), §1 Habits (Schedule changes, Joining a challenge), §3 DynamoDB, §4 Services

## Open questions

- **Timing suggestions (US-REC-03):** are they replaced by goal suggestions, or do both stay? assignment.md asks for timing suggestions.
- **Suggested value (US-REC-08):** how is the lower goal worked out? Proposal: the median of the daily totals in the period, rounded to a step for the unit (for example 15 for minutes).
- **Step per unit (US-REC-08):** what step is used for other units (km, steps, glasses, pages)?
- **When a day counts as short (US-REC-08):** is any shortfall enough to suggest, or only a shortfall above a threshold (for example more than 20% below the goal)?
- **`times` goals (US-REC-08):** do goal suggestions also apply to `times` habits with `times_per_day` above 1 (for example 3 times a day lowered to 2)?
- **Daily totals (US-REC-08):** undoing a log doesn't emit `activity.logged`, so totals summed from those events can be wrong. Should the daily totals come from analytics over REST instead?
- **"7 days or 15 logs" (US-REC-08):** which applies when?
- **Frequency suggestions (US-REC-04):** does the goal suggestion replace them, or do they stay for schedule changes (for example `daily` to `times_per_week`)?
- **20% gap (US-REC-03):** 20% of what? A percentage of the preferred time behaves very differently in the morning and the evening. Proposal: 20% of a 24-hour day, which is a gap of more than 4 h 48 min.
- **Times around midnight (US-REC-03):** logs at 23:50 and 00:10 are 20 minutes apart, but a plain median and a plain gap treat them as almost 24 hours apart. Should times be measured on a 24-hour circle, so that the gap is always the shorter way around?
- **Re-suggesting (US-REC-03):** if a user ignores or dismisses a timing suggestion, when can it be suggested again?
- **Frequency rule (US-REC-04):** what triggers a suggestion and what does it propose? For example:
  - lower the target after a `down` trend or a `weekRate` below 50% for several weeks;
  - raise it after 4 weeks at 100%?

  Which schedule changes are allowed (fewer days, `times_per_week` instead of `daily`, a smaller target)?
- **Interest signals (US-REC-05):**
  - What drives an interest suggestion: categories of habits the user tracks but hasn't picked as interests, or challenges they joined?
  - Is "Other" ever suggested?
- **Recommendation lifecycle (US-REC-06 and 07):**
  - What statuses does a recommendation have (`pending`, `applied`, `dismissed`, `expired`)?
  - Can a user dismiss one?
  - Do suggestions expire?
  - Once dismissed, can the same suggestion come back later?
- **Duplicates (US-REC-03 to 05):** how many open suggestions can a habit have at once? Should a new suggestion replace an older pending one of the same type?
- **Stale suggestions (US-REC-07):** what happens when a suggestion no longer fits at apply time? For example, the habit was archived or its schedule changed after the suggestion was made.
- **How "Apply" calls other services (US-REC-07):**
  - Does `recommendation-service` call `activity-service` and `user-service` over REST as the user, keeping RLS?
  - Or does the frontend call those services directly and then mark the recommendation applied?
- **Archived and paused habits (US-REC-03 and 04):** should suggestions be made for paused or archived habits?
- **`recommendation.created` (US-REC-03 to 05):** who consumes it? The frontend gets updates by SSE or polling, but no service is listed as a consumer.
- **Recommendation logic:** are suggestions rule-based, as above, or is an ML or LLM model in scope?
