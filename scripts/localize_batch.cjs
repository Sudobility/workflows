#!/usr/bin/env node
/**
 * Batch Localization Script (Translation API)
 *
 * Translates all missing locale strings using a batch translation API.
 * Groups strings together and translates to all target languages in one pass,
 * limiting total translations (strings × languages) to a configurable batch size.
 *
 * Usage:
 *   node localize_batch.cjs <locales-dir> <endpoint-url> [options]
 *
 * Arguments:
 *   locales-dir    Path to the locales directory (e.g., ./public/locales)
 *   endpoint-url   Translation API endpoint URL
 *
 * Options:
 *   --api-key <key>    API key for Bearer token auth (or set WHISPERLY_API_KEY env var)
 *   --env <file>       Path to .env file
 *   --batch-limit <n>  Max total translations per API call (strings × languages, default: 50)
 *
 * Example:
 *   node localize_batch.cjs ./public/locales https://api.whisperly.dev/api/v1/translate/xxx/yyy
 *   node localize_batch.cjs ./public/locales https://api.whisperly.dev/api/v1/translate/xxx/yyy --api-key wh_xxx
 *   node localize_batch.cjs ./public/locales https://api.whisperly.dev/api/v1/translate/xxx/yyy --env ./.env.local
 */

const fs = require('fs');
const path = require('path');

// --- CLI Argument Parsing ---

const args = process.argv.slice(2);

function printUsage() {
  console.error('Usage: node localize_batch.cjs <locales-dir> <endpoint-url> [options]');
  console.error('');
  console.error('Arguments:');
  console.error('  locales-dir        Path to the locales directory (e.g., ./public/locales)');
  console.error('  endpoint-url       Translation API endpoint URL');
  console.error('');
  console.error('Options:');
  console.error('  --api-key <key>    API key for Bearer auth (or set WHISPERLY_API_KEY env var)');
  console.error('  --env <file>       Path to .env file');
  console.error('  --batch-limit <n>  Max translations per API call (strings × languages, default: 50)');
  console.error('  --lang-batch <n>   Max languages per API call (default: all at once)');
  console.error('  --word-limit <n>   Target words × languages per API call (default: 1000).')
  console.error('                     Controls batching only — all strings are always translated.');
  console.error('  --keep <term>      Brand/proper noun to keep verbatim (repeatable). Also');
  console.error('                     reads comma-separated LOCALIZE_KEEP_TERMS env var.');
  console.error('  --only <key>       Translate ONLY leaf fields whose key is <key> (repeatable),');
  console.error('                     e.g. --only whatsNew. All other fields are left untouched.');
}

let localesDir = null;
let endpointUrl = null;
let apiKey = null;
let envFile = null;
let batchLimit = 500;
let langBatch = 0; // 0 = all languages at once
let wordLimit = 1000; // max words × languages per API call
let keepTerms = []; // brand/proper nouns to never translate (e.g. the app name)
let onlyKeys = []; // if set, translate ONLY leaf fields whose key is in this list

for (let i = 0; i < args.length; i++) {
  const arg = args[i];
  if (arg === '--api-key' && args[i + 1]) {
    apiKey = args[++i];
  } else if (arg === '--env' && args[i + 1]) {
    envFile = path.resolve(process.cwd(), args[++i]);
  } else if (arg === '--batch-limit' && args[i + 1]) {
    batchLimit = parseInt(args[++i], 10);
  } else if (arg === '--lang-batch' && args[i + 1]) {
    langBatch = parseInt(args[++i], 10);
  } else if (arg === '--word-limit' && args[i + 1]) {
    wordLimit = parseInt(args[++i], 10);
  } else if (arg === '--keep' && args[i + 1]) {
    keepTerms.push(args[++i]);
  } else if (arg === '--only' && args[i + 1]) {
    onlyKeys.push(args[++i]);
  } else if (arg === '--help' || arg === '-h') {
    printUsage();
    process.exit(0);
  } else if (arg.startsWith('--')) {
    console.error(`Unknown option: ${arg}`);
    printUsage();
    process.exit(1);
  } else if (!localesDir) {
    localesDir = path.resolve(process.cwd(), arg);
  } else if (!endpointUrl) {
    endpointUrl = arg;
  }
}

if (!localesDir || !endpointUrl) {
  printUsage();
  process.exit(1);
}

if (!fs.existsSync(localesDir)) {
  console.error(`Error: Locales directory not found: ${localesDir}`);
  process.exit(1);
}

// --- Environment Setup ---

function loadEnvFile(filePath) {
  if (!fs.existsSync(filePath)) return;
  const content = fs.readFileSync(filePath, 'utf8');
  for (const line of content.split('\n')) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    const eqIdx = trimmed.indexOf('=');
    if (eqIdx === -1) continue;
    const key = trimmed.slice(0, eqIdx).trim();
    let val = trimmed.slice(eqIdx + 1).trim();
    if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
      val = val.slice(1, -1);
    }
    process.env[key] = val;
  }
}

loadEnvFile(path.join(process.cwd(), '.env'));
loadEnvFile(path.join(process.cwd(), '.env.local'));
if (envFile) loadEnvFile(envFile);

if (!apiKey) apiKey = process.env.WHISPERLY_API_KEY;
if (!apiKey) {
  console.error('Error: API key not provided. Use --api-key or set WHISPERLY_API_KEY env var.');
  process.exit(1);
}

// Brand/proper-noun terms to keep verbatim: CLI --keep wins, else env var.
if (keepTerms.length === 0 && process.env.LOCALIZE_KEEP_TERMS) {
  keepTerms = process.env.LOCALIZE_KEEP_TERMS.split(',').map(s => s.trim()).filter(Boolean);
}

// --- Source / Target Setup ---

const sourceDir = path.join(localesDir, 'en');

if (!fs.existsSync(sourceDir)) {
  console.error(`Error: Source directory not found: ${sourceDir}`);
  console.error('Expected English locale files in: <locales-dir>/en/');
  process.exit(1);
}

const targetLanguages = [
  'de', 'es', 'fr', 'it', 'ja', 'ko',
  'pt', 'ru', 'sv', 'th', 'uk', 'vi', 'zh', 'zh-hant',
];

console.log('='.repeat(60));
console.log('Batch Localization Script');
console.log('='.repeat(60));
console.log(`Source: ${sourceDir}`);
console.log(`Endpoint: ${endpointUrl}`);
console.log(`Batch limit: ${batchLimit} (strings × languages)`);
console.log(`Lang batch: ${langBatch || 'all'} languages per API call`);
console.log(`Word limit: ${wordLimit} (words × languages per API call)`);
console.log(`Languages: ${targetLanguages.join(', ')}`);
console.log('='.repeat(60));

// --- RTL Cleaning ---

function cleanRTLText(text) {
  return text
    .replace(/[\u200E\u200F\u202A-\u202E]/g, '')
    .replace(/[\u0000-\u001F\u007F-\u009F]/g, '')
    .replace(/[\u061C]/g, '')
    .replace(/[\uFEFF]/g, '')
    .trim();
}

// --- Non-translatable values ---

/**
 * Strings that are data, not prose, and must pass through verbatim: URLs, email
 * addresses, and ISO dates. Sending these to the translator corrupts them (e.g. a
 * support URL or a date getting "translated"), so they are never sent and are copied
 * straight from the source into every target file.
 */
function isNonTranslatable(value) {
  const v = String(value).trim();
  if (!v) return false;
  if (/^(https?|ftp):\/\/\S+$/i.test(v)) return true; // URL with scheme
  if (/^www\.\S+$/i.test(v)) return true;             // bare www URL
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v)) return true; // email address
  if (/^\d{4}-\d{2}-\d{2}$/.test(v)) return true;     // ISO date (YYYY-MM-DD)
  return false;
}

// --- Brand term protection ---

function escapeRegExp(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * Replace each keep-term (brand/proper noun) with a sentinel the translator leaves
 * untouched, so the name is never translated inside otherwise-translatable prose.
 * Restored verbatim by restoreTerms() after translation.
 */
function protectTerms(text) {
  if (!keepTerms.length) return text;
  let out = String(text);
  keepTerms.forEach((term, i) => {
    out = out.replace(new RegExp(`\\b${escapeRegExp(term)}\\b`, 'gi'), `__DNT${i}__`);
  });
  return out;
}

function restoreTerms(text) {
  if (!keepTerms.length) return text;
  return String(text).replace(/__DNT(\d+)__/g, (m, i) => (keepTerms[Number(i)] ?? m));
}

// --- JSON Traversal Helpers ---

function flattenStrings(obj, prefix = '') {
  // Handle top-level arrays with bracket notation to match buildTargetObject
  if (Array.isArray(obj)) {
    const result = [];
    for (let i = 0; i < obj.length; i++) {
      const p = `${prefix}[${i}]`;
      if (typeof obj[i] === 'string') {
        result.push({ path: p, value: obj[i] });
      } else if (typeof obj[i] === 'object' && obj[i] !== null) {
        result.push(...flattenStrings(obj[i], p));
      }
    }
    return result;
  }
  const result = [];
  for (const [key, value] of Object.entries(obj)) {
    const p = prefix ? `${prefix}.${key}` : key;
    if (typeof value === 'string') {
      result.push({ path: p, value });
    } else if (Array.isArray(value)) {
      for (let i = 0; i < value.length; i++) {
        if (typeof value[i] === 'string') {
          result.push({ path: `${p}[${i}]`, value: value[i] });
        } else if (typeof value[i] === 'object' && value[i] !== null) {
          result.push(...flattenStrings(value[i], `${p}[${i}]`));
        }
      }
    } else if (typeof value === 'object' && value !== null) {
      result.push(...flattenStrings(value, p));
    }
  }
  return result;
}

function getNestedValue(obj, dotPath) {
  const parts = dotPath.replace(/\[(\d+)\]/g, '.$1').split('.');
  let current = obj;
  for (const part of parts) {
    if (current == null) return undefined;
    current = current[part];
  }
  return current;
}

/**
 * Build a target translation object by walking the source structure.
 * For each leaf string: use existing translation if valid, else use new translation, else fallback to source.
 */
function buildTargetObject(source, existing, newTranslations, lang, prefix = '') {
  if (typeof source === 'string') {
    if (source === '') return '';
    // URLs, emails and dates are copied straight from the source, never translated.
    if (isNonTranslatable(source)) return source;
    // Use existing valid translation
    if (existing && typeof existing === 'string' && existing.trim() !== '') {
      return existing;
    }
    // Use new translation
    if (newTranslations[prefix] != null) {
      let translated = newTranslations[prefix];
      if (lang === 'ar') translated = cleanRTLText(translated);
      return translated;
    }
    // No translation available — omit from output so the key stays
    // "missing" for the next run. i18next will fall back to the source
    // language at runtime.
    return undefined;
  }

  if (Array.isArray(source)) {
    return source.map((item, i) => {
      const itemPath = `${prefix}[${i}]`;
      if (typeof item === 'string') {
        const built = buildTargetObject(item, existing?.[i], newTranslations, lang, itemPath);
        // In arrays, fall back to source string to preserve array shape
        return built !== undefined ? built : item;
      }
      if (typeof item === 'object' && item !== null) {
        const built = buildTargetObject(item, existing?.[i], newTranslations, lang, itemPath);
        // In arrays, fall back to source object to preserve array shape
        return built !== undefined ? built : item;
      }
      return item;
    });
  }

  if (typeof source === 'object' && source !== null) {
    const result = {};
    for (const [key, value] of Object.entries(source)) {
      const p = prefix ? `${prefix}.${key}` : key;
      const built = buildTargetObject(value, existing?.[key], newTranslations, lang, p);
      if (built !== undefined) {
        result[key] = built;
      }
    }
    return Object.keys(result).length > 0 ? result : undefined;
  }

  return source;
}

// --- Store-listing length limits ---

// Apple App Store keywords field is capped at 100 characters. A translated
// keyword string is often longer than the English source, so after a locale is
// built we drop whole comma-separated keywords from the END until it fits,
// never leaving a truncated keyword. Returns true if anything was trimmed.
const APPLE_KEYWORDS_MAX = 100;

function trimKeywordsInPlace(obj, lang) {
  const kw = obj?.appleAppStore?.keywords;
  if (typeof kw !== 'string' || kw.length <= APPLE_KEYWORDS_MAX) return false;
  const parts = kw.split(',').map(s => s.trim()).filter(Boolean);
  const dropped = [];
  while (parts.length && parts.join(',').length > APPLE_KEYWORDS_MAX) {
    dropped.push(parts.pop());
  }
  obj.appleAppStore.keywords = parts.join(',');
  if (dropped.length) {
    console.log(
      `  [${lang}] keywords over ${APPLE_KEYWORDS_MAX} chars; dropped ${dropped.length}: ${dropped.reverse().join(', ')}`
    );
  }
  return true;
}

// --- API Call ---

const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

/**
 * A 5xx caused by unparseable LLM output is deterministic for a given payload:
 * the service replies with the identical body every time, so resending it can
 * never succeed. Splitting the language set changes the payload, and the halves
 * normally translate fine. Matched narrowly on purpose — an auth or transport
 * failure from the LLM backend is not payload-dependent, so it should fall
 * through to the plain backoff retry below instead of fanning out calls.
 */
function isUnparseableLlmOutput(message) {
  return (
    /HTTP 5\d\d/.test(message) &&
    /JSON Parse error|Unexpected token|invalid JSON|Expected '[}\]]'/i.test(message)
  );
}

async function translateBatch(strings, targetLangs, retryCount = 0) {
  const maxRetries = 3;
  try {
    const payload = { strings, target_languages: targetLangs };
    const payloadJson = JSON.stringify(payload);
    const curlCmd = `curl -X POST '${endpointUrl}' \\\n` +
      `  -H 'Authorization: Bearer ${apiKey}' \\\n` +
      `  -H 'Content-Type: application/json' \\\n` +
      `  -d '${payloadJson.replace(/'/g, "'\\''")}'`;
    console.log(`  cURL:\n${curlCmd}`);

    const startTime = Date.now();
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 300000);

    const response = await fetch(endpointUrl, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${apiKey}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(payload),
      signal: controller.signal,
    });

    clearTimeout(timeout);

    if (!response.ok) {
      throw new Error(`HTTP ${response.status}: ${await response.text()}`);
    }

    const data = await response.json();
    const elapsed = ((Date.now() - startTime) / 1000).toFixed(1);
    console.log(`  Response: success=${data.success}, languages=[${Object.keys(data.data?.translations || {}).join(', ')}] (${elapsed}s)`);

    if (!data.success) {
      throw new Error(`API returned success=false: ${JSON.stringify(data)}`);
    }

    return data.data.translations;
  } catch (error) {
    // Auth/permission failures are not transient: the same key and endpoint will
    // be rejected on every retry and every language-split. Fail fast so the real
    // error surfaces immediately instead of after minutes of pointless retries.
    if (/\bHTTP 40[13]\b/.test(error.message)) throw error;
    // Split before burning retries on a payload that will fail identically.
    const splittable = targetLangs.length > 1;
    if (splittable && (isUnparseableLlmOutput(error.message) || retryCount >= maxRetries)) {
      const mid = Math.ceil(targetLangs.length / 2);
      const left = targetLangs.slice(0, mid);
      const right = targetLangs.slice(mid);
      console.warn(
        `  API error: ${error.message}.\n  Splitting languages into [${left.join(', ')}] + [${right.join(', ')}] and retrying...`
      );
      const leftResult = await translateBatch(strings, left);
      const rightResult = await translateBatch(strings, right);
      return { ...leftResult, ...rightResult };
    }

    if (retryCount < maxRetries) {
      const waitSec = (retryCount + 1) * 3;
      console.warn(
        `  API error: ${error.message}. Retrying in ${waitSec}s (${retryCount + 1}/${maxRetries})...`
      );
      await delay(waitSec * 1000);
      return translateBatch(strings, targetLangs, retryCount + 1);
    }
    throw error;
  }
}

// --- Main ---

async function main() {
  const files = fs.readdirSync(sourceDir).filter(f => f.endsWith('.json'));
  console.log(`\nFound ${files.length} JSON file(s) to process\n`);

  let totalNew = 0;
  let totalSkipped = 0;

  for (const file of files) {
    console.log(`Processing: ${file}`);
    console.log('-'.repeat(40));

    const sourceContent = JSON.parse(fs.readFileSync(path.join(sourceDir, file), 'utf8'));
    // Drop tool config (e.g. the `localize` block) — it is not localizable content and
    // must not be flattened, translated, or copied into target files.
    if (sourceContent && typeof sourceContent === 'object' && !Array.isArray(sourceContent)) {
      delete sourceContent.localize;
    }
    let allStrings = flattenStrings(sourceContent);

    // --only <key>: restrict to leaf fields whose final path segment is one of
    // the given keys (e.g. `whatsNew`, matching appleAppStore.whatsNew and
    // microsoftStore.whatsNew). Every other field is left exactly as-is — not
    // sent to the API, and preserved in the output via buildTargetObject, which
    // keeps any existing translation and omits still-missing ones.
    if (onlyKeys.length) {
      const lastKey = (p) => p.replace(/\[\d+\]$/, '').split('.').pop();
      allStrings = allStrings.filter(e => onlyKeys.includes(lastKey(e.path)));
      if (allStrings.length === 0) {
        console.log(`  No fields matching --only ${onlyKeys.join(',')} in ${file}, skipping.\n`);
        continue;
      }
    }

    // Load existing translations for each language
    const existingByLang = {};
    for (const lang of targetLanguages) {
      const targetFile = path.join(localesDir, lang, file);
      if (fs.existsSync(targetFile)) {
        existingByLang[lang] = JSON.parse(fs.readFileSync(targetFile, 'utf8'));
      } else {
        existingByLang[lang] = {};
      }
    }

    // Find which paths are missing per language
    const missingPathsByLang = {};
    const allMissingPaths = new Set();

    for (const lang of targetLanguages) {
      missingPathsByLang[lang] = new Set();
      for (const { path: p, value } of allStrings) {
        if (value === '') continue;
        if (isNonTranslatable(value)) continue; // URLs, emails, dates: never translate
        const existing = getNestedValue(existingByLang[lang], p);
        if (!existing || (typeof existing === 'string' && existing.trim() === '')) {
          missingPathsByLang[lang].add(p);
          allMissingPaths.add(p);
        }
      }
    }

    // Collect entries that need translation (source order, unique by path)
    const missingEntries = allStrings.filter(e => allMissingPaths.has(e.path) && e.value !== '');

    if (missingEntries.length === 0) {
      console.log('  No missing translations, skipping.\n');
      totalSkipped += allStrings.filter(e => e.value !== '').length * targetLanguages.length;
      continue;
    }

    // Only translate to languages that actually have gaps
    const langsWithMissing = targetLanguages.filter(lang => missingPathsByLang[lang].size > 0);

    console.log(
      `  ${missingEntries.length} string(s) to translate across ${langsWithMissing.length} language(s)`
    );

    // Word count helper
    const countWords = (s) => s.split(/\s+/).filter(Boolean).length;

    console.log(`  Will batch dynamically based on word limit (${wordLimit} words × languages)`);

    // Store translations: translationsByLang[lang][path] = translated string
    const translationsByLang = {};
    for (const lang of langsWithMissing) {
      translationsByLang[lang] = {};
    }

    // Helper: save all translated files for this source file
    function saveTranslatedFiles() {
      for (const lang of targetLanguages) {
        const targetDir = path.join(localesDir, lang);
        fs.mkdirSync(targetDir, { recursive: true });

        const targetObj = buildTargetObject(
          sourceContent,
          existingByLang[lang],
          translationsByLang[lang] || {},
          lang
        );

        if (targetObj === undefined) continue;

        // Enforce the Apple keywords length cap on the localized string.
        trimKeywordsInPlace(targetObj, lang);

        const targetFile = path.join(targetDir, file);
        const jsonString = JSON.stringify(targetObj, null, 2);

        // Validate JSON for Arabic (RTL)
        if (lang === 'ar') {
          try {
            JSON.parse(jsonString);
          } catch (jsonError) {
            console.error(`  JSON validation failed for Arabic: ${jsonError.message}`);
            continue;
          }
        }

        fs.writeFileSync(targetFile, jsonString, 'utf8');
      }
    }

    // Batch multiple strings per call. The two limits apply to the complete
    // payload: strings × languages and words × languages.
    const wordCounts = missingEntries.map(entry => countWords(entry.value));
    const maxWords = Math.max(...wordCounts, 1);
    const maxLangsPerCall = Math.max(
      Math.min(
        langsWithMissing.length,
        langBatch || langsWithMissing.length,
        Math.floor(wordLimit / maxWords) || 1
      ),
      1
    );

    const langChunks = [];
    for (let l = 0; l < langsWithMissing.length; l += maxLangsPerCall) {
      langChunks.push(langsWithMissing.slice(l, l + maxLangsPerCall));
    }

    for (let lc = 0; lc < langChunks.length; lc++) {
      const langChunk = langChunks[lc];
      const maxStrings = Math.max(Math.floor(batchLimit / langChunk.length), 1);
      const maxBatchWords = Math.max(Math.floor(wordLimit / langChunk.length), 1);

      for (let start = 0; start < missingEntries.length;) {
        const batchEntries = [];
        let batchWords = 0;

        while (start + batchEntries.length < missingEntries.length && batchEntries.length < maxStrings) {
          const nextWords = wordCounts[start + batchEntries.length];
          if (batchEntries.length > 0 && batchWords + nextWords > maxBatchWords) break;
          batchEntries.push(missingEntries[start + batchEntries.length]);
          batchWords += nextWords;
        }

        const batchStart = start + 1;
        const batchEnd = start + batchEntries.length;
        const langLabel = langChunks.length > 1 ? ` [langs ${lc + 1}/${langChunks.length}]` : '';
        console.log(
          `  ${batchStart}-${batchEnd}/${missingEntries.length}${langLabel}: ` +
          `~${batchWords} words × ${langChunk.length} lang(s), ${batchEntries.length} string(s)`
        );

        try {
          const translations = await translateBatch(
            batchEntries.map(entry => protectTerms(entry.value)),
            langChunk
          );

          for (const lang of langChunk) {
            const translated = translations[lang];
            if (!translated || translated.length !== batchEntries.length) {
              console.warn(
                `  Warning: expected ${batchEntries.length} translations for ${lang}, ` +
                `received ${translated?.length || 0}`
              );
              continue;
            }
            for (let j = 0; j < batchEntries.length; j++) {
              if (translated[j]) {
                translationsByLang[lang][batchEntries[j].path] = restoreTerms(translated[j]);
              }
            }
          }
        } catch (error) {
          console.error(`  FATAL: API failed at strings ${batchStart}-${batchEnd}${langLabel}: ${error.message}`);
          console.error('  Saving translations from completed strings before stopping...');
          saveTranslatedFiles();
          process.exit(1);
        }

        start += batchEntries.length;

        // Save after each API call so progress is preserved.
        saveTranslatedFiles();
      }
    }

    // Final stats
    for (const lang of targetLanguages) {
      const newCount = missingPathsByLang[lang].size;
      const skippedCount = allStrings.filter(e => e.value !== '').length - newCount;
      totalNew += newCount;
      totalSkipped += skippedCount;

      if (newCount > 0) {
        console.log(`  ${lang}: ${newCount} new, ${skippedCount} existing`);
      }
    }

    console.log(`  Done: ${file}\n`);
  }

  console.log('='.repeat(60));
  console.log(`Completed! ${totalNew} new translations, ${totalSkipped} existing.`);
  console.log('='.repeat(60));
}

main().catch(error => {
  console.error('Fatal error:', error);
  process.exit(1);
});
