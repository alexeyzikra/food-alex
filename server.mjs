#!/usr/bin/env node

import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';
import { spawn } from 'node:child_process';
import { mkdir, readFile, writeFile, unlink, stat } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';

const __filename = fileURLToPath(import.meta.url);
const ROOT_DIR = path.dirname(__filename);

const APP_ID = 'chto-ya-el';
const BACKUP_VERSION = 3;
const HOST = '127.0.0.1';
const PORT = Number(process.env.PORT || 4780);
const DATA_DIR = path.resolve(process.env.FOOD_DATA_DIR || path.join(ROOT_DIR, 'data'));
const PHOTOS_DIR = path.join(DATA_DIR, 'photos');
const DB_PATH = path.join(DATA_DIR, 'food.db');
const APP_FILE = path.join(ROOT_DIR, 'index.html');
const OPEN_BROWSER = process.env.NO_OPEN !== '1';

const MAX_PHOTO_BYTES = 15 * 1024 * 1024;
const MAX_PHOTOS = 5;
const MAX_MEAL_BODY_BYTES = 64 * 1024 * 1024;
const MAX_BACKUP_BODY_BYTES = 512 * 1024 * 1024;
const SLOT_VALUES = new Set(['breakfast', 'lunch', 'dinner', 'other']);
const PHOTO_MIME_EXT = {
  'image/jpeg': '.jpg',
  'image/png': '.png',
  'image/webp': '.webp',
  'image/gif': '.gif'
};

const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'X-Frame-Options': 'DENY',
  'Cross-Origin-Resource-Policy': 'same-origin'
};

let db;

/* ---------- Ошибки и утилиты ---------- */

function httpError(status, message) {
  const error = new Error(message);
  error.status = status;
  return error;
}

function pad2(value) {
  return String(value).padStart(2, '0');
}

function todayStr() {
  const now = new Date();
  return `${now.getFullYear()}-${pad2(now.getMonth() + 1)}-${pad2(now.getDate())}`;
}

function isValidDateStr(value) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const [year, month, day] = value.split('-').map(Number);
  const date = new Date(Date.UTC(year, month - 1, day));
  return date.getUTCFullYear() === year &&
    date.getUTCMonth() === month - 1 &&
    date.getUTCDate() === day;
}

function sanitizePhotoName(name) {
  const clean = String(name || 'photo').replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 200);
  return clean || 'photo';
}

function displayDataDir() {
  const relative = path.relative(ROOT_DIR, DATA_DIR);
  if (relative && !relative.startsWith('..') && !path.isAbsolute(relative)) {
    return relative.split(path.sep).join('/');
  }
  return DATA_DIR;
}

/* ---------- SQLite ---------- */

function initDatabase() {
  db = new DatabaseSync(DB_PATH);
  db.exec('PRAGMA journal_mode = WAL;');
  db.exec('PRAGMA busy_timeout = 5000;');
  db.exec('PRAGMA foreign_keys = ON;');
  db.exec(`
    CREATE TABLE IF NOT EXISTS meals (
      id TEXT PRIMARY KEY,
      date TEXT NOT NULL,
      slot TEXT NOT NULL,
      custom_type TEXT NOT NULL DEFAULT '',
      caption TEXT NOT NULL DEFAULT '',
      position INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS meal_photos (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      meal_id TEXT NOT NULL,
      file TEXT NOT NULL UNIQUE,
      mime TEXT NOT NULL,
      name TEXT NOT NULL DEFAULT '',
      position INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      FOREIGN KEY (meal_id) REFERENCES meals(id) ON DELETE CASCADE
    );
    CREATE TABLE IF NOT EXISTS meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_meals_date ON meals(date);
    CREATE INDEX IF NOT EXISTS idx_meal_photos_meal ON meal_photos(meal_id, position, id);
  `);
  migrateLegacySinglePhotos();
  migrateMealPositions();
  db.exec('CREATE INDEX IF NOT EXISTS idx_meals_date_position ON meals(date, position, id);');
}

function migrateLegacySinglePhotos() {
  const columns = db.prepare('PRAGMA table_info(meals)').all().map((column) => column.name);
  const legacyColumns = ['photo_file', 'photo_mime', 'photo_name'].filter((name) => columns.includes(name));
  if (!legacyColumns.length) return;

  db.exec('BEGIN IMMEDIATE;');
  try {
    if (columns.includes('photo_file')) {
      const rows = db.prepare(`
        SELECT id, photo_file, photo_mime, photo_name, created_at
        FROM meals
        WHERE photo_file IS NOT NULL AND photo_file <> ''
      `).all();
      const insert = db.prepare(`
        INSERT OR IGNORE INTO meal_photos (meal_id, file, mime, name, position, created_at)
        VALUES (?, ?, ?, ?, 0, ?)
      `);
      for (const row of rows) {
        insert.run(
          row.id,
          row.photo_file,
          row.photo_mime || 'image/jpeg',
          row.photo_name || '',
          row.created_at
        );
      }
    }
    for (const column of legacyColumns) {
      db.exec(`ALTER TABLE meals DROP COLUMN ${column};`);
    }
    db.exec('COMMIT;');
  } catch (error) {
    try {
      db.exec('ROLLBACK;');
    } catch (rollbackError) {
      /* Исходная ошибка важнее. */
    }
    throw error;
  }
}

function migrateMealPositions() {
  const columns = db.prepare('PRAGMA table_info(meals)').all().map((column) => column.name);
  if (columns.includes('position')) return;

  db.exec('BEGIN IMMEDIATE;');
  try {
    db.exec('ALTER TABLE meals ADD COLUMN position INTEGER NOT NULL DEFAULT 0;');
    const dates = db.prepare('SELECT DISTINCT date FROM meals ORDER BY date ASC').all();
    const selectIds = db.prepare('SELECT id FROM meals WHERE date = ? ORDER BY created_at ASC, id ASC');
    const updatePosition = db.prepare('UPDATE meals SET position = ? WHERE id = ?');
    for (const row of dates) {
      selectIds.all(row.date).forEach((meal, index) => {
        updatePosition.run(index, meal.id);
      });
    }
    db.exec('COMMIT;');
  } catch (error) {
    try {
      db.exec('ROLLBACK;');
    } catch (rollbackError) {
      /* Исходная ошибка важнее. */
    }
    throw error;
  }
}

function setMeta(key, value) {
  db.prepare(`
    INSERT INTO meta (key, value) VALUES (?, ?)
    ON CONFLICT(key) DO UPDATE SET value = excluded.value
  `).run(key, value);
}

function getMeta(key) {
  const row = db.prepare('SELECT value FROM meta WHERE key = ?').get(key);
  return row ? row.value : null;
}

function runTransaction(callback) {
  db.exec('BEGIN IMMEDIATE;');
  try {
    const result = callback();
    db.exec('COMMIT;');
    return result;
  } catch (error) {
    try {
      db.exec('ROLLBACK;');
    } catch (rollbackError) {
      /* Исходная ошибка важнее. */
    }
    throw error;
  }
}

function photoRowToEntry(row) {
  return {
    id: row.id,
    url: `/media/${encodeURIComponent(row.file)}`,
    name: row.name || ''
  };
}

function rowToEntry(row, photos = []) {
  return {
    id: row.id,
    date: row.date,
    slot: row.slot,
    customType: row.custom_type || '',
    caption: row.caption || '',
    position: Number(row.position) || 0,
    photos: photos.map(photoRowToEntry),
    createdAt: row.created_at,
    updatedAt: row.updated_at
  };
}

function getPhotosForMeal(mealId) {
  return db.prepare(`
    SELECT * FROM meal_photos
    WHERE meal_id = ?
    ORDER BY position ASC, id ASC
  `).all(mealId);
}

function getEntry(mealId) {
  const row = db.prepare('SELECT * FROM meals WHERE id = ?').get(mealId);
  if (!row) return null;
  return rowToEntry(row, getPhotosForMeal(mealId));
}

function rowsToEntries(rows) {
  const photoRows = db.prepare(`
    SELECT * FROM meal_photos
    ORDER BY meal_id ASC, position ASC, id ASC
  `).all();
  const photosByMeal = new Map();
  for (const photo of photoRows) {
    if (!photosByMeal.has(photo.meal_id)) photosByMeal.set(photo.meal_id, []);
    photosByMeal.get(photo.meal_id).push(photo);
  }
  return rows.map((row) => rowToEntry(row, photosByMeal.get(row.id) || []));
}

/* ---------- Фотографии ---------- */

function decodePhotoDataUrl(dataUrl, name) {
  if (typeof dataUrl !== 'string') {
    throw httpError(400, 'Некорректные данные фотографии.');
  }
  const match = /^data:(image\/[a-zA-Z0-9.+-]+);base64,([\s\S]+)$/.exec(dataUrl.trim());
  if (!match) {
    throw httpError(400, 'Фотография должна быть в формате base64 (JPEG, PNG, WebP или GIF).');
  }
  const mime = match[1].toLowerCase();
  if (!PHOTO_MIME_EXT[mime]) {
    throw httpError(400, 'Этот формат фотографии не поддерживается.');
  }
  const buffer = Buffer.from(match[2].replace(/\s+/g, ''), 'base64');
  if (!buffer.length) {
    throw httpError(400, 'Пустая фотография.');
  }
  if (buffer.length > MAX_PHOTO_BYTES) {
    throw httpError(413, 'Фотография слишком большая.');
  }
  return {
    buffer,
    mime,
    name: sanitizePhotoName(name)
  };
}

function decodePhotoObject(photo) {
  if (!photo || typeof photo !== 'object' || Array.isArray(photo)) {
    throw httpError(400, 'Некорректное описание фотографии.');
  }
  const dataUrl = typeof photo.dataUrl === 'string' ? photo.dataUrl : photo.data;
  return decodePhotoDataUrl(dataUrl, photo.name);
}

async function writePhotoFile(decoded) {
  const filename = `photo-${randomUUID()}${PHOTO_MIME_EXT[decoded.mime]}`;
  await writeFile(path.join(PHOTOS_DIR, filename), decoded.buffer, { flag: 'wx' });
  return filename;
}

async function removePhotoFile(filename) {
  if (!filename) return;
  const safeName = path.basename(filename);
  if (safeName !== filename) return;
  try {
    await unlink(path.join(PHOTOS_DIR, safeName));
  } catch (error) {
    if (error.code !== 'ENOENT') console.error(`Не удалось удалить фото ${safeName}:`, error.message);
  }
}

function photoPath(filename) {
  const safeName = path.basename(filename);
  if (safeName !== filename) throw httpError(400, 'Некорректное имя файла.');
  return path.join(PHOTOS_DIR, safeName);
}

/* ---------- Валидация записи ---------- */

function parseMealFields(body, { allowFuture = false, requireCaption = false } = {}) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    throw httpError(400, 'Некорректные данные записи.');
  }
  const date = typeof body.date === 'string' ? body.date : '';
  if (!isValidDateStr(date)) {
    throw httpError(400, 'Некорректная дата.');
  }
  if (!allowFuture && date > todayStr()) {
    throw httpError(400, 'Нельзя записать еду на будущий день.');
  }
  const slot = typeof body.slot === 'string' ? body.slot : '';
  if (!SLOT_VALUES.has(slot)) {
    throw httpError(400, 'Некорректный тип приёма пищи.');
  }
  const customType = slot === 'other' ? String(body.customType ?? '').trim() : '';
  if (customType.length > 80) {
    throw httpError(400, 'Слишком длинное название приёма пищи.');
  }
  if (slot === 'other' && !customType) {
    throw httpError(400, 'Напишите название приёма пищи.');
  }
  const caption = typeof body.caption === 'string' ? body.caption.trim() : '';
  if (caption.length > 1000) {
    throw httpError(400, 'Слишком длинная подпись.');
  }
  if (requireCaption && !caption) {
    throw httpError(400, 'Добавьте подпись — без неё запись сохранить нельзя.');
  }
  return { date, slot, customType, caption };
}

function validateId(id) {
  if (typeof id !== 'string' || !id.trim() || id.length > 200) {
    throw httpError(400, 'Некорректный идентификатор записи.');
  }
  return id;
}

/* ---------- Операции с записями ---------- */

function parsePhotoListForSave(body, existingPhotos) {
  let rawList;
  if (Object.prototype.hasOwnProperty.call(body, 'photos')) {
    if (!Array.isArray(body.photos)) {
      throw httpError(400, 'Некорректный список фотографий.');
    }
    rawList = body.photos;
  } else if (Object.prototype.hasOwnProperty.call(body, 'photo')) {
    rawList = body.photo === null ? [] : [body.photo];
  } else {
    rawList = existingPhotos.map((photo) => ({ id: photo.id }));
  }
  if (rawList.length > MAX_PHOTOS) {
    throw httpError(400, `Можно добавить не больше ${MAX_PHOTOS} фотографий.`);
  }

  const existingIds = new Set(existingPhotos.map((photo) => photo.id));
  const seenIds = new Set();
  const items = [];
  for (const raw of rawList) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw httpError(400, 'Некорректный элемент списка фотографий.');
    }
    if (Object.prototype.hasOwnProperty.call(raw, 'dataUrl') || Object.prototype.hasOwnProperty.call(raw, 'data')) {
      items.push({ kind: 'new', decoded: decodePhotoObject(raw) });
      continue;
    }
    if (!Object.prototype.hasOwnProperty.call(raw, 'id')) {
      throw httpError(400, 'Некорректный элемент списка фотографий.');
    }
    const photoId = Number(raw.id);
    if (!Number.isInteger(photoId) || photoId <= 0) {
      throw httpError(400, 'Некорректный идентификатор фотографии.');
    }
    if (!existingIds.has(photoId)) {
      throw httpError(400, 'Фотография не принадлежит этой записи.');
    }
    if (seenIds.has(photoId)) {
      throw httpError(400, 'Фотография указана дважды.');
    }
    seenIds.add(photoId);
    items.push({ kind: 'existing', id: photoId });
  }

  return {
    items,
    removedPhotos: existingPhotos.filter((photo) => !seenIds.has(photo.id))
  };
}

function nextEntryPosition(date) {
  const row = db.prepare('SELECT COALESCE(MAX(position), -1) + 1 AS next FROM meals WHERE date = ?').get(date);
  return Number(row && row.next) || 0;
}

function reorderDay(date, ids) {
  if (!isValidDateStr(date)) {
    throw httpError(400, 'Некорректная дата.');
  }
  if (!Array.isArray(ids) || ids.length > 10000 || ids.some((id) => typeof id !== 'string')) {
    throw httpError(400, 'Некорректный порядок записей.');
  }
  if (new Set(ids).size !== ids.length) {
    throw httpError(400, 'Запись указана в порядке дважды.');
  }

  const rows = db.prepare('SELECT id FROM meals WHERE date = ? ORDER BY position ASC, id ASC').all(date);
  const existingIds = new Set(rows.map((row) => row.id));
  if (rows.length !== ids.length || ids.some((id) => !existingIds.has(id))) {
    throw httpError(409, 'Список записей этого дня изменился. Обновите страницу и попробуйте снова.');
  }

  runTransaction(() => {
    const updatePosition = db.prepare('UPDATE meals SET position = ? WHERE id = ? AND date = ?');
    ids.forEach((id, index) => {
      const result = updatePosition.run(index, id, date);
      if (result.changes !== 1) {
        throw new Error('Не удалось обновить порядок записей.');
      }
    });
  });

  return { ok: true, date, ids };
}

async function saveMeal(id, body) {
  const fields = parseMealFields(body, { requireCaption: true });
  const existingRow = db.prepare('SELECT * FROM meals WHERE id = ?').get(id);
  const existingPhotos = existingRow ? getPhotosForMeal(id) : [];
  const { items, removedPhotos } = parsePhotoListForSave(body, existingPhotos);

  const writtenFiles = [];
  try {
    for (let position = 0; position < items.length; position += 1) {
      const item = items[position];
      item.position = position;
      if (item.kind === 'new') {
        const file = await writePhotoFile(item.decoded);
        writtenFiles.push(file);
        item.file = file;
        item.mime = item.decoded.mime;
        item.name = item.decoded.name;
      }
    }
  } catch (error) {
    for (const file of writtenFiles) await removePhotoFile(file);
    throw error;
  }

  const now = new Date().toISOString();
  try {
    runTransaction(() => {
      if (existingRow) {
        const currentRow = db.prepare('SELECT date, position FROM meals WHERE id = ?').get(id);
        if (!currentRow) {
          throw new Error('Запись уже удалена. Обновите страницу.');
        }
        const entryPosition = currentRow.date === fields.date && Number.isInteger(currentRow.position)
          ? currentRow.position
          : nextEntryPosition(fields.date);
        db.prepare(`
          UPDATE meals
          SET date = ?, slot = ?, custom_type = ?, caption = ?, position = ?, updated_at = ?
          WHERE id = ?
        `).run(fields.date, fields.slot, fields.customType, fields.caption, entryPosition, now, id);
        for (const photo of removedPhotos) {
          db.prepare('DELETE FROM meal_photos WHERE id = ? AND meal_id = ?').run(photo.id, id);
        }
        const updatePosition = db.prepare('UPDATE meal_photos SET position = ? WHERE id = ? AND meal_id = ?');
        const insertPhoto = db.prepare(`
          INSERT INTO meal_photos (meal_id, file, mime, name, position, created_at)
          VALUES (?, ?, ?, ?, ?, ?)
        `);
        for (const item of items) {
          if (item.kind === 'existing') {
            updatePosition.run(item.position, item.id, id);
          } else {
            insertPhoto.run(id, item.file, item.mime, item.name, item.position, now);
          }
        }
      } else {
        const entryPosition = nextEntryPosition(fields.date);
        db.prepare(`
          INSERT INTO meals (id, date, slot, custom_type, caption, position, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        `).run(id, fields.date, fields.slot, fields.customType, fields.caption, entryPosition, now, now);
        const insertPhoto = db.prepare(`
          INSERT INTO meal_photos (meal_id, file, mime, name, position, created_at)
          VALUES (?, ?, ?, ?, ?, ?)
        `);
        for (const item of items) {
          if (item.kind !== 'new') {
            throw new Error('Внутренняя ошибка списка фотографий.');
          }
          insertPhoto.run(id, item.file, item.mime, item.name, item.position, now);
        }
      }
    });
  } catch (error) {
    for (const file of writtenFiles) await removePhotoFile(file);
    throw error;
  }

  for (const photo of removedPhotos) {
    await removePhotoFile(photo.file);
  }
  return getEntry(id);
}

async function deleteMeal(id) {
  const existing = db.prepare('SELECT id FROM meals WHERE id = ?').get(id);
  if (!existing) return;
  const photos = getPhotosForMeal(id).map((photo) => photo.file);
  runTransaction(() => {
    db.prepare('DELETE FROM meal_photos WHERE meal_id = ?').run(id);
    db.prepare('DELETE FROM meals WHERE id = ?').run(id);
  });
  for (const file of photos) {
    await removePhotoFile(file);
  }
}

async function clearMeals() {
  const files = db.prepare('SELECT file FROM meal_photos').all().map((row) => row.file);
  runTransaction(() => {
    db.prepare('DELETE FROM meal_photos').run();
    db.prepare('DELETE FROM meals').run();
  });
  for (const file of files) {
    await removePhotoFile(file);
  }
  return files.length;
}

async function getInfo() {
  const counts = db.prepare(`
    SELECT
      (SELECT COUNT(*) FROM meals) AS count,
      (SELECT COUNT(*) FROM meal_photos) AS photos
  `).get();
  let dbBytes = 0;
  for (const filename of [DB_PATH, `${DB_PATH}-wal`]) {
    try {
      dbBytes += (await stat(filename)).size;
    } catch (error) {
      /* Размер базы — не критичная информация. */
    }
  }
  let photoBytes = 0;
  const photoRows = db.prepare('SELECT file FROM meal_photos').all();
  for (const row of photoRows) {
    try {
      const fileStats = await stat(photoPath(row.file));
      if (fileStats.isFile()) photoBytes += fileStats.size;
    } catch (error) {
      /* Если файл пропал, просто не учитываем его. */
    }
  }
  return {
    app: APP_ID,
    count: Number(counts.count) || 0,
    photos: Number(counts.photos) || 0,
    dbBytes,
    photoBytes,
    lastBackupAt: getMeta('last_backup_at'),
    dataDir: displayDataDir()
  };
}

/* ---------- Резервные копии ---------- */

async function buildBackup() {
  const rows = db.prepare('SELECT * FROM meals ORDER BY date ASC, position ASC, id ASC').all();
  const entries = [];
  for (const row of rows) {
    const photos = [];
    for (const photoRow of getPhotosForMeal(row.id)) {
      try {
        const buffer = await readFile(photoPath(photoRow.file));
        const mime = photoRow.mime || 'image/jpeg';
        photos.push({
          type: mime,
          name: photoRow.name || 'photo.jpg',
          data: `data:${mime};base64,${buffer.toString('base64')}`
        });
      } catch (error) {
        console.error(`Не удалось прочитать фото ${photoRow.file} при создании копии:`, error.message);
      }
    }
    entries.push({
      id: row.id,
      date: row.date,
      slot: row.slot,
      customType: row.custom_type || '',
      caption: row.caption || '',
      position: Number(row.position) || 0,
      photos,
      createdAt: row.created_at,
      updatedAt: row.updated_at
    });
  }
  const exportedAt = new Date().toISOString();
  setMeta('last_backup_at', exportedAt);
  return {
    app: APP_ID,
    version: BACKUP_VERSION,
    exportedAt,
    entries
  };
}

function compareBackupEntries(a, b) {
  const dateA = a && typeof a === 'object' && typeof a.date === 'string' ? a.date : '';
  const dateB = b && typeof b === 'object' && typeof b.date === 'string' ? b.date : '';
  if (dateA !== dateB) return dateA < dateB ? -1 : 1;

  const positionA = a && typeof a === 'object' ? Number(a.position) : NaN;
  const positionB = b && typeof b === 'object' ? Number(b.position) : NaN;
  if (Number.isFinite(positionA) && Number.isFinite(positionB) && positionA !== positionB) {
    return positionA - positionB;
  }

  const createdA = a && typeof a === 'object' && typeof a.createdAt === 'string' ? a.createdAt : '';
  const createdB = b && typeof b === 'object' && typeof b.createdAt === 'string' ? b.createdAt : '';
  return createdA < createdB ? -1 : createdA > createdB ? 1 : 0;
}

async function importBackup(payload) {
  if (!payload || payload.app !== APP_ID || !Array.isArray(payload.entries)) {
    throw httpError(400, 'Это не файл резервной копии «Что я ел».');
  }
  if (payload.version != null && Number(payload.version) > BACKUP_VERSION) {
    throw httpError(400, 'Копия создана в более новой версии дневника. Обновите дневник и попробуйте снова.');
  }

  const now = new Date().toISOString();
  let added = 0;
  let updated = 0;
  let skipped = 0;
  let invalid = 0;
  let future = 0;
  const dates = [];

  const entriesToImport = [...payload.entries].sort(compareBackupEntries);

  for (const raw of entriesToImport) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      invalid += 1;
      continue;
    }
    if (typeof raw.id !== 'string' || !raw.id.trim() || raw.id.length > 200) {
      invalid += 1;
      continue;
    }

    let fields;
    try {
      fields = parseMealFields(raw, { allowFuture: true });
    } catch (error) {
      invalid += 1;
      continue;
    }
    if (fields.date > todayStr()) {
      future += 1;
      continue;
    }

    const createdAt = typeof raw.createdAt === 'string' ? raw.createdAt : now;
    const updatedAt = typeof raw.updatedAt === 'string' ? raw.updatedAt : createdAt;
    const existing = db.prepare('SELECT * FROM meals WHERE id = ?').get(raw.id);
    if (existing) {
      const existingStamp = existing.updated_at || existing.created_at || '';
      if (!(updatedAt > existingStamp)) {
        skipped += 1;
        continue;
      }
    }

    let rawPhotos;
    if (Object.prototype.hasOwnProperty.call(raw, 'photos')) {
      if (!Array.isArray(raw.photos) || raw.photos.length > MAX_PHOTOS) {
        invalid += 1;
        continue;
      }
      rawPhotos = raw.photos;
    } else if (raw.photo != null) {
      rawPhotos = [raw.photo];
    } else {
      rawPhotos = [];
    }

    const decodedPhotos = [];
    let photoDataError = false;
    for (const rawPhoto of rawPhotos) {
      try {
        decodedPhotos.push(decodePhotoObject(rawPhoto));
      } catch (error) {
        photoDataError = true;
        break;
      }
    }
    if (photoDataError) {
      invalid += 1;
      continue;
    }

    const oldPhotoFiles = existing ? getPhotosForMeal(raw.id).map((photo) => photo.file) : [];
    const writtenFiles = [];
    try {
      for (const decodedPhoto of decodedPhotos) {
        writtenFiles.push(await writePhotoFile(decodedPhoto));
      }
      runTransaction(() => {
        if (existing) {
          const currentRow = db.prepare('SELECT date, position FROM meals WHERE id = ?').get(raw.id);
          if (!currentRow) {
            throw new Error('Запись уже удалена. Обновите страницу.');
          }
          const entryPosition = currentRow.date === fields.date && Number.isInteger(currentRow.position)
            ? currentRow.position
            : nextEntryPosition(fields.date);
          db.prepare(`
            UPDATE meals
            SET date = ?, slot = ?, custom_type = ?, caption = ?,
                position = ?, created_at = ?, updated_at = ?
            WHERE id = ?
          `).run(fields.date, fields.slot, fields.customType, fields.caption, entryPosition, createdAt, updatedAt, raw.id);
          db.prepare('DELETE FROM meal_photos WHERE meal_id = ?').run(raw.id);
        } else {
          const entryPosition = nextEntryPosition(fields.date);
          db.prepare(`
            INSERT INTO meals
              (id, date, slot, custom_type, caption, position, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
          `).run(raw.id, fields.date, fields.slot, fields.customType, fields.caption, entryPosition, createdAt, updatedAt);
        }
        const insertPhoto = db.prepare(`
          INSERT INTO meal_photos (meal_id, file, mime, name, position, created_at)
          VALUES (?, ?, ?, ?, ?, ?)
        `);
        decodedPhotos.forEach((decodedPhoto, position) => {
          insertPhoto.run(raw.id, writtenFiles[position], decodedPhoto.mime, decodedPhoto.name, position, now);
        });
      });
      for (const oldFile of oldPhotoFiles) await removePhotoFile(oldFile);
      if (existing) updated += 1;
      else added += 1;
      dates.push(fields.date);
    } catch (error) {
      for (const file of writtenFiles) await removePhotoFile(file);
      throw error;
    }
  }

  dates.sort();
  return {
    added,
    updated,
    skipped,
    invalid,
    future,
    latestDate: dates.length ? dates[dates.length - 1] : null
  };
}

/* ---------- HTTP ---------- */

async function readJson(req, limit) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > limit) {
      throw httpError(413, 'Слишком большой запрос.');
    }
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString('utf8');
  if (!text.trim()) return {};
  try {
    return JSON.parse(text);
  } catch (error) {
    throw httpError(400, 'Некорректный JSON.');
  }
}

function sendJson(res, status, payload, extraHeaders = {}) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
    ...SECURITY_HEADERS,
    ...extraHeaders
  });
  res.end(body);
}

function decodeSegment(segment) {
  try {
    return decodeURIComponent(segment);
  } catch (error) {
    throw httpError(400, 'Некорректный адрес.');
  }
}

async function serveIndex(res) {
  let html;
  try {
    html = await readFile(APP_FILE);
  } catch (error) {
    throw httpError(500, 'Не удалось прочитать index.html.');
  }
  res.writeHead(200, {
    'Content-Type': 'text/html; charset=utf-8',
    'Content-Length': html.length,
    'Cache-Control': 'no-store',
    ...SECURITY_HEADERS
  });
  res.end(html);
}

async function serveMedia(res, filename) {
  const row = db.prepare('SELECT file, mime FROM meal_photos WHERE file = ? LIMIT 1').get(filename);
  if (!row) throw httpError(404, 'Фотография не найдена.');
  let data;
  try {
    data = await readFile(photoPath(row.file));
  } catch (error) {
    if (error.code === 'ENOENT') throw httpError(404, 'Фотография не найдена.');
    throw error;
  }
  res.writeHead(200, {
    'Content-Type': row.mime || 'image/jpeg',
    'Content-Length': data.length,
    'Cache-Control': 'public, max-age=31536000, immutable',
    ...SECURITY_HEADERS
  });
  res.end(data);
}

async function handleApi(req, res, segments) {
  const resource = segments[1] || '';

  if (resource === 'info') {
    if (segments.length !== 2 || req.method !== 'GET') throw httpError(405, 'Метод не поддерживается.');
    sendJson(res, 200, await getInfo());
    return;
  }

  if (resource === 'days') {
    if (segments.length !== 4 || segments[3] !== 'order') throw httpError(404, 'Страница не найдена.');
    if (req.method !== 'PUT') throw httpError(405, 'Метод не поддерживается.');
    const body = await readJson(req, 1024 * 1024);
    sendJson(res, 200, reorderDay(segments[2], body.ids));
    return;
  }

  if (resource === 'meals') {
    if (segments.length === 2) {
      if (req.method === 'GET') {
        const rows = db.prepare('SELECT * FROM meals ORDER BY date DESC, position ASC, id ASC').all();
        sendJson(res, 200, rowsToEntries(rows));
        return;
      }
      if (req.method === 'DELETE') {
        const removedPhotos = await clearMeals();
        sendJson(res, 200, { ok: true, removedPhotos });
        return;
      }
      throw httpError(405, 'Метод не поддерживается.');
    }

    if (segments.length === 3) {
      const id = validateId(segments[2]);
      if (req.method === 'PUT') {
        const body = await readJson(req, MAX_MEAL_BODY_BYTES);
        const saved = await saveMeal(id, body);
        sendJson(res, 200, saved);
        return;
      }
      if (req.method === 'DELETE') {
        await deleteMeal(id);
        sendJson(res, 200, { ok: true });
        return;
      }
      throw httpError(405, 'Метод не поддерживается.');
    }
    throw httpError(404, 'Запись не найдена.');
  }

  if (resource === 'backup') {
    if (segments.length !== 2) throw httpError(404, 'Страница не найдена.');
    if (req.method === 'GET') {
      const payload = await buildBackup();
      const filename = `chto-ya-el-${todayStr()}.json`;
      sendJson(res, 200, payload, {
        'Content-Disposition': `attachment; filename="${filename}"`
      });
      return;
    }
    if (req.method === 'POST') {
      const payload = await readJson(req, MAX_BACKUP_BODY_BYTES);
      const result = await importBackup(payload);
      sendJson(res, 200, result);
      return;
    }
    throw httpError(405, 'Метод не поддерживается.');
  }

  throw httpError(404, 'Страница не найдена.');
}

async function handleRequest(req, res) {
  try {
    const url = new URL(req.url || '/', `http://${HOST}:${PORT}`);
    const pathname = url.pathname;

    if (req.method === 'GET' && (pathname === '/' || pathname === '/index.html')) {
      await serveIndex(res);
      return;
    }
    if (pathname === '/favicon.ico') {
      res.writeHead(204, { 'Cache-Control': 'public, max-age=86400' });
      res.end();
      return;
    }

    const segments = pathname.split('/').filter(Boolean).map(decodeSegment);

    if (segments[0] === 'api') {
      if (req.headers['x-diary-request'] !== '1') {
        throw httpError(403, 'Доступ запрещён.');
      }
      await handleApi(req, res, segments);
      return;
    }
    if (segments[0] === 'media' && segments.length === 2 && req.method === 'GET') {
      await serveMedia(res, segments[1]);
      return;
    }
    throw httpError(404, 'Страница не найдена.');
  } catch (error) {
    const status = Number(error && error.status) || 500;
    if (status >= 500) console.error(error);
    if (res.headersSent) {
      res.end();
      return;
    }
    sendJson(res, status, {
      error: status >= 500 ? 'Внутренняя ошибка локального сервера.' : (error.message || 'Ошибка запроса.')
    });
  }
}

/* ---------- Запуск ---------- */

function openBrowser(url) {
  if (!OPEN_BROWSER) return;
  let command;
  let args;
  if (process.platform === 'darwin') {
    command = 'open';
    args = [url];
  } else if (process.platform === 'win32') {
    command = 'cmd';
    args = ['/c', 'start', '', url];
  } else {
    command = 'xdg-open';
    args = [url];
  }
  try {
    const child = spawn(command, args, { stdio: 'ignore', detached: true });
    child.on('error', () => {});
    child.unref();
  } catch (error) {
    /* Если браузер не открылся автоматически, адрес всё равно напечатан в терминале. */
  }
}

async function handleListenError(error, serverUrl) {
  if (error && error.code === 'EADDRINUSE') {
    try {
      const response = await fetch(`${serverUrl}api/info`, {
        headers: { 'X-Diary-Request': '1' },
        signal: AbortSignal.timeout(1500)
      });
      const info = await response.json();
      if (info && info.app === APP_ID) {
        console.log(`Дневник уже запущен: ${serverUrl}`);
        openBrowser(serverUrl);
        process.exit(0);
      }
    } catch (checkError) {
      /* На порту может быть чужое приложение — сообщим об этом ниже. */
    }
    console.error(`Порт ${PORT} занят другой программой. Закройте её или запустите сервер с другим портом: PORT=4781 node server.mjs`);
    process.exit(1);
  }
  console.error('Не удалось запустить локальный сервер:', error);
  process.exit(1);
}

async function main() {
  await mkdir(PHOTOS_DIR, { recursive: true });
  initDatabase();

  const serverUrl = `http://${HOST}:${PORT}/`;
  const server = http.createServer((req, res) => {
    handleRequest(req, res);
  });
  server.on('error', (error) => {
    handleListenError(error, serverUrl);
  });
  server.listen(PORT, HOST, () => {
    console.log('');
    console.log('  Дневник питания запущен');
    console.log(`  Открыть: ${serverUrl}`);
    console.log(`  База:    ${DB_PATH}`);
    console.log(`  Фото:    ${PHOTOS_DIR}`);
    console.log('');
    console.log('  Пока это окно открыто — сайт работает.');
    console.log('  Остановить: Ctrl+C или просто закрыть окно.');
    console.log('');
    openBrowser(serverUrl);
  });

  const shutdown = () => {
    try {
      server.close();
      db.close();
    } catch (error) {
      /* Игнорируем ошибки при закрытии. */
    }
    process.exit(0);
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

main().catch((error) => {
  console.error('Не удалось запустить дневник:', error);
  process.exit(1);
});
