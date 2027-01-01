const test = require('node:test')
const assert = require('node:assert/strict')
const { mkdtempSync, rmSync } = require('node:fs')
const { tmpdir } = require('node:os')
const { join } = require('node:path')

const dataDir = mkdtempSync(join(tmpdir(), 'focustime-recurrence-'))
process.env.FOCUSMYTIME_DATA_DIR = dataDir

const { db, initDatabase } = require('../dist/db/schema')
initDatabase()

function ensureUser (userId) {
  db.prepare(
    `INSERT INTO users (id, username, password_hash, created_at, updated_at)
     VALUES (?, ?, 'test-hash', 0, 0)
     ON CONFLICT(id) DO NOTHING`
  ).run(userId, userId)
}

const {
  addDaysToYmd,
  getNextDate,
  getNextDateOnOrAfter,
  parseRecurrenceConfig
} = require('../dist/domain/recurrence')
const {
  calendarDay,
  completeTask,
  createTask,
  updateTask
} = require('../dist/domain/tasks')
const { writeRecords } = require('../dist/domain/records')
const { todayYmd, formatYmd } = require('../dist/domain/time')

test.after(() => {
  try {
    rmSync(dataDir, { recursive: true, force: true })
  } catch (_) { /* ignore */ }
})

test('parseRecurrenceConfig strips invalid values and empty arrays', () => {
  const weekly = parseRecurrenceConfig({
    frequency: 'weekly',
    interval: 0,
    daysOfWeek: [0, 8]
  })
  assert.equal(weekly.interval, 1)
  assert.equal(weekly.daysOfWeek, undefined)

  const monthly = parseRecurrenceConfig({
    frequency: 'monthly',
    monthlyMode: 'date',
    daysOfMonth: [31, 15, 15, 99],
    overflowPolicy: 'skip'
  })
  assert.deepEqual(monthly.daysOfMonth, [15, 31])
  assert.equal(monthly.overflowPolicy, 'skip')
})

test('monthly skip policy skips non-existent day inside same month', () => {
  const config = parseRecurrenceConfig({
    frequency: 'monthly',
    monthlyMode: 'date',
    daysOfMonth: [15, 31],
    overflowPolicy: 'skip'
  })
  const next = getNextDate({ year: 2026, month: 2, day: 15 }, config)
  assert.deepEqual(next, { year: 2026, month: 3, day: 15 })
})

test('overdue daily recurrence moves to tomorrow', () => {
  const config = parseRecurrenceConfig({ frequency: 'daily', interval: 1 })
  const tomorrow = addDaysToYmd('2027-01-01', 1)
  assert.equal(tomorrow, '2027-01-02')
  assert.equal(getNextDateOnOrAfter('2026-12-20', config, tomorrow), '2027-01-02')
})

test('createTask and updateTask auto-fill dueDate when recurrence is set', () => {
  const userId = 'u-recur-1'
  ensureUser(userId)
  const expectedToday = todayYmd(userId)

  const created = createTask(userId, {
    title: '每日打卡',
    recurrence: { frequency: 'daily', interval: 1 }
  })
  assert.equal(created.dueDate, expectedToday)

  const plain = createTask(userId, { title: '普通任务' })
  assert.equal(plain.dueDate, null)
  const updated = updateTask(userId, plain.id, {
    recurrence: { frequency: 'weekly', interval: 1 }
  })
  assert.equal(updated.dueDate, expectedToday)
})

test('completeTask sets nextDue strictly after today and clears isMyDay', () => {
  const userId = 'u-recur-2'
  ensureUser(userId)
  const today = todayYmd(userId)
  const tomorrow = addDaysToYmd(today, 1)
  const pastDue = addDaysToYmd(today, -5)

  const task = createTask(userId, {
    title: '过期每日任务',
    dueDate: pastDue,
    isMyDay: true,
    recurrence: { frequency: 'daily', interval: 1 }
  })
  const { task: completed, nextTask } = completeTask(userId, task.id)
  assert.equal(completed.completed, true)
  assert.equal(completed.recurrenceConfig, null)
  assert.ok(nextTask)
  assert.equal(nextTask.dueDate, tomorrow)
  assert.equal(nextTask.isMyDay, false)
  assert.equal(nextTask.myDayAddedAt, null)
})

test('calendarDay excludes archived recurring tasks after archive date', () => {
  const userId = 'u-recur-3'
  ensureUser(userId)
  const archiveTs = Date.now() + 1000
  const archiveDate = formatYmd(archiveTs, 'UTC')
  const startDate = addDaysToYmd(archiveDate, -3)
  const beforeDate = addDaysToYmd(archiveDate, -1)
  const afterDate = addDaysToYmd(archiveDate, 1)

  const task = createTask(userId, {
    title: '已归档循环任务',
    dueDate: startDate,
    recurrence: { frequency: 'daily', interval: 1 }
  })
  writeRecords(userId, 'tasks', [{
    id: task.id,
    updatedAt: archiveTs,
    data: {
      archived: true,
      archivedAt: archiveTs
    }
  }])

  const before = calendarDay(userId, beforeDate, 'UTC')
  assert.equal(before.tasks.some((item) => item.id === task.id), true)

  const after = calendarDay(userId, afterDate, 'UTC')
  assert.equal(after.tasks.some((item) => item.id === task.id), false)
})
