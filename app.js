(() => {
  'use strict';

  const SAMPLE_TEXT = `欢迎使用深色护眼双语听力阅读！
Today we will practice mixed Chinese and English listening on iPhone.

你可以上下滑动屏幕，把想听的那一句移到屏幕正中间（字体会变成淡蓝色），然后直接按底部的“朗读”按钮就会从这里开始读。
For example, Large Language Models help us read and understand documents efficiently.

暂停时轻触任意英文单词，就能听到发音并查看有道解析；点右上角 ✏️ 还能直接修改笔记并同步到原文件。
Before going to sleep, you can also set a 10 to 60 minute sleep timer so it stops automatically.`;

  const hasNativeBridge = Boolean(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nativeBridge);

  let reqCounter = 0;
  const pendingReqs = new Map();

  window.__nativeCallback = (reqId, payload) => {
    const resolver = pendingReqs.get(reqId);
    if (resolver) {
      pendingReqs.delete(reqId);
      resolver(payload);
    }
  };

  function callNative(action, data = {}) {
    if (!hasNativeBridge) return Promise.resolve(null);
    return new Promise((resolve) => {
      const reqId = `req_${++reqCounter}`;
      pendingReqs.set(reqId, resolve);
      window.webkit.messageHandlers.nativeBridge.postMessage({ reqId, action, data });
    });
  }

  // DOM 元素
  const docsDrawerBtn = document.getElementById('docsDrawerBtn');
  const currentDocTitle = document.getElementById('currentDocTitle');
  const importBtn = document.getElementById('importBtn');
  const fileInput = document.getElementById('fileInput');
  const editBtn = document.getElementById('editBtn');
  const exportBtn = document.getElementById('exportBtn');
  const vocabBtn = document.getElementById('vocabBtn');
  const vocabCountBadge = document.getElementById('vocabCountBadge');
  const settingsBtn = document.getElementById('settingsBtn');

  const statusText = document.getElementById('statusText');
  const sleepTimerBtn = document.getElementById('sleepTimerBtn');
  const sleepTimerLabel = document.getElementById('sleepTimerLabel');
  const progressBadge = document.getElementById('progressBadge');

  const readerContainer = document.getElementById('readerContainer');
  const centerGuide = document.getElementById('centerGuide');
  const emptyState = document.getElementById('emptyState');
  const loadSampleBtn = document.getElementById('loadSampleBtn');
  const contentArea = document.getElementById('contentArea');

  const editorArea = document.getElementById('editorArea');
  const editorSyncHint = document.getElementById('editorSyncHint');
  const cancelEditBtn = document.getElementById('cancelEditBtn');
  const saveEditBtn = document.getElementById('saveEditBtn');
  const editorTextarea = document.getElementById('editorTextarea');

  const speedRange = document.getElementById('speedRange');
  const speedValue = document.getElementById('speedValue');
  const speedChips = Array.from(document.querySelectorAll('.chip[data-speed]'));
  const prevBtn = document.getElementById('prevBtn');
  const playPauseBtn = document.getElementById('playPauseBtn');
  const playPauseIcon = document.getElementById('playPauseIcon');
  const playPauseLabel = document.getElementById('playPauseLabel');
  const stopBtn = document.getElementById('stopBtn');
  const nextBtn = document.getElementById('nextBtn');

  const sheetBackdrop = document.getElementById('sheetBackdrop');
  const wordSheet = document.getElementById('wordSheet');
  const sheetWordSpeakBtn = document.getElementById('sheetWordSpeakBtn');
  const sheetWord = document.getElementById('sheetWord');
  const sheetPhonetic = document.getElementById('sheetPhonetic');
  const sheetSource = document.getElementById('sheetSource');
  const sheetMeanings = document.getElementById('sheetMeanings');
  const sheetExamples = document.getElementById('sheetExamples');
  const closeWordSheetBtn = document.getElementById('closeWordSheetBtn');

  const docsSheet = document.getElementById('docsSheet');
  const docsList = document.getElementById('docsList');
  const closeDocsSheetBtn = document.getElementById('closeDocsSheetBtn');

  const vocabSheet = document.getElementById('vocabSheet');
  const vocabList = document.getElementById('vocabList');
  const closeVocabSheetBtn = document.getElementById('closeVocabSheetBtn');

  const settingsSheet = document.getElementById('settingsSheet');
  const zhVoiceSelect = document.getElementById('zhVoiceSelect');
  const enVoiceSelect = document.getElementById('enVoiceSelect');
  const tapLookupToggle = document.getElementById('tapLookupToggle');
  const closeSettingsSheetBtn = document.getElementById('closeSettingsSheetBtn');

  const timerSheet = document.getElementById('timerSheet');
  const closeTimerSheetBtn = document.getElementById('closeTimerSheetBtn');
  const timerOptions = Array.from(document.querySelectorAll('.timer-option'));

  const exportSheet = document.getElementById('exportSheet');
  const closeExportSheetBtn = document.getElementById('closeExportSheetBtn');
  const exportOptions = Array.from(document.querySelectorAll('.export-option'));

  // 应用状态
  const state = {
    docName: null,
    rawText: '',
    isMarkdown: false,
    isExternalSynced: false,
    paragraphs: [],
    sentences: [],
    currentIndex: 0,
    status: 'idle', // 'idle' | 'playing' | 'paused'
    rate: 1.0,
    activeWord: '',
    isEditing: false,
    browserSessionId: 0,
    scrollRaf: null,
    sleepEndTime: 0,
    sleepMinutes: 0,
    sleepInterval: null,
  };

  // ---------------- 文本解析与中英文切分 ----------------

  function cleanMarkdownLine(line) {
    return line
      .replace(/^#{1,6}\s+/, '')
      .replace(/^>\s?/, '')
      .replace(/^[-*+]\s+/, '')
      .replace(/^\d+\.\s+/, '')
      .replace(/!\[([^\]]*)\]\([^)]+\)/g, '$1')
      .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
      .replace(/`{1,3}([^`]+)`{1,3}/g, '$1')
      .replace(/(\*\*|__|\*|_)(.*?)\1/g, '$2')
      .trim();
  }

  function splitIntoSentences(text) {
    const results = [];
    let buffer = '';
    for (let i = 0; i < text.length; i += 1) {
      const ch = text[i];
      buffer += ch;
      const isZhEnd = ch === '。' || ch === '！' || ch === '？' || ch === '；';
      const prev = text[i - 1] || '';
      const next = text[i + 1] || '';
      const isDecimal = ch === '.' && /\d/.test(prev) && /\d/.test(next);
      const isEllipsis = ch === '.' && (prev === '.' || next === '.');
      const isEnEnd = !isDecimal && !isEllipsis && (ch === '.' || ch === '!' || ch === '?');
      if (isZhEnd || isEnEnd) {
        while (i + 1 < text.length && /[”’"')）\]】]/.test(text[i + 1])) {
          i += 1;
          buffer += text[i];
        }
        const t = buffer.trim();
        if (t) results.push(t);
        buffer = '';
      }
    }
    const tail = buffer.trim();
    if (tail) results.push(tail);
    return results;
  }

  function parseDocument(rawText, isMarkdown) {
    const lines = rawText.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    const sentences = [];
    const paragraphs = [];
    let inCodeBlock = false;
    for (const rawLine of lines) {
      let line = rawLine.trim();
      if (isMarkdown && line.startsWith('```')) {
        inCodeBlock = !inCodeBlock;
        continue;
      }
      if (!line) continue;
      if (isMarkdown && !inCodeBlock) {
        if (/^[-*_]{3,}$/.test(line)) continue;
        line = cleanMarkdownLine(line);
      }
      if (!line) continue;
      const lineSentences = splitIntoSentences(line);
      if (lineSentences.length === 0) continue;
      const paraIndices = [];
      for (const s of lineSentences) {
        paraIndices.push(sentences.length);
        sentences.push(s);
      }
      paragraphs.push(paraIndices);
    }
    return { paragraphs, sentences };
  }

  function splitLanguageSegments(sentence) {
    const tokenRegex = /([\u4e00-\u9fff\u3400-\u4dbf]+|[A-Za-z0-9]+(?:['’.-][A-Za-z0-9]+)*|[^\u4e00-\u9fff\u3400-\u4dbfA-Za-z0-9]+)/g;
    const tokens = sentence.match(tokenRegex) || [sentence];
    const hasZh = (s) => /[\u4e00-\u9fff\u3400-\u4dbf]/.test(s);
    const hasEn = (s) => /[A-Za-z]/.test(s);
    const hasDigit = (s) => /\d/.test(s);
    const defaultLang = hasZh(sentence) ? 'zh' : 'en';
    const segs = [];

    for (const token of tokens) {
      let lang = null;
      if (hasZh(token)) lang = 'zh';
      else if (hasEn(token)) lang = 'en';
      else if (hasDigit(token)) lang = segs.length > 0 ? segs[segs.length - 1].lang : defaultLang;
      else {
        if (segs.length > 0) {
          segs[segs.length - 1].text += token;
          continue;
        }
        lang = defaultLang;
      }
      if (segs.length > 0 && segs[segs.length - 1].lang === lang) {
        segs[segs.length - 1].text += token;
      } else {
        segs.push({ lang, text: token });
      }
    }
    return segs.filter((s) => /[\u4e00-\u9fff\u3400-\u4dbfA-Za-z0-9]/.test(s.text));
  }

  // ---------------- 底部抽屉管理 ----------------

  function closeAllSheets() {
    sheetBackdrop.classList.add('hidden');
    wordSheet.classList.add('hidden');
    docsSheet.classList.add('hidden');
    vocabSheet.classList.add('hidden');
    settingsSheet.classList.add('hidden');
    timerSheet.classList.add('hidden');
    exportSheet.classList.add('hidden');
  }

  function openSheet(sheetEl) {
    closeAllSheets();
    sheetBackdrop.classList.remove('hidden');
    sheetEl.classList.remove('hidden');
  }

  // ---------------- 播放控制（原生桥接 + 浏览器预览兜底） ----------------

  window.__onNativePlaybackState = (payload) => {
    if (!payload) return;
    state.status = payload.status || 'idle';
    if (typeof payload.currentIndex === 'number') {
      state.currentIndex = payload.currentIndex;
    }
    if (payload.sleepEnded) {
      clearSleepTimerUI();
      statusText.textContent = '🌙 睡眠定时已到，已自动停止并保存进度';
    }
    updateHighlightAndUI(state.status === 'playing');
  };

  window.__onNativeDocLoaded = (doc) => {
    if (!doc || doc.text == null) return;
    loadTextContent(
      doc.text,
      doc.name,
      Boolean(doc.isMarkdown),
      doc.currentIndex || 0,
      Boolean(doc.isExternalSynced)
    );
  };

  function browserSpeakSentence(idx, segIdx = 0) {
    if (idx >= state.sentences.length) {
      browserStop();
      return;
    }
    state.currentIndex = idx;
    state.status = 'playing';
    updateHighlightAndUI(true);

    const segs = splitLanguageSegments(state.sentences[idx]);
    if (segs.length === 0 || segIdx >= segs.length) {
      browserSpeakSentence(idx + 1, 0);
      return;
    }
    const seg = segs[segIdx];
    const u = new SpeechSynthesisUtterance(seg.text);
    u.lang = seg.lang === 'zh' ? 'zh-CN' : 'en-US';
    u.rate = state.rate;
    const mySid = state.browserSessionId;
    u.onend = () => {
      if (mySid !== state.browserSessionId || state.status !== 'playing') return;
      if (segIdx + 1 < segs.length) browserSpeakSentence(idx, segIdx + 1);
      else browserSpeakSentence(idx + 1, 0);
    };
    u.onerror = () => {
      if (mySid !== state.browserSessionId || state.status !== 'playing') return;
      state.status = 'paused';
      updateHighlightAndUI(false);
    };
    window.speechSynthesis.speak(u);
  }

  function browserStop() {
    state.browserSessionId += 1;
    if ('speechSynthesis' in window) window.speechSynthesis.cancel();
    state.status = 'idle';
    updateHighlightAndUI(false);
  }

  async function playFrom(index) {
    if (state.sentences.length === 0 || state.isEditing) return;
    const clamped = Math.max(0, Math.min(index, state.sentences.length - 1));
    if (hasNativeBridge) {
      const payload = state.sentences.map((text) => ({
        text,
        segments: splitLanguageSegments(text),
      }));
      await callNative('playFrom', {
        docName: state.docName || '未命名文档',
        index: clamped,
        rate: state.rate,
        sentences: payload,
      });
    } else {
      state.browserSessionId += 1;
      if ('speechSynthesis' in window) window.speechSynthesis.cancel();
      setTimeout(() => browserSpeakSentence(clamped, 0), 30);
    }
  }

  async function pausePlayback() {
    if (state.status !== 'playing') return;
    if (hasNativeBridge) {
      await callNative('pause');
    } else {
      state.browserSessionId += 1;
      if ('speechSynthesis' in window) window.speechSynthesis.cancel();
      state.status = 'paused';
      updateHighlightAndUI(false);
    }
  }

  async function togglePlayPause() {
    if (state.sentences.length === 0 || state.isEditing) return;
    if (state.status === 'playing') {
      await pausePlayback();
    } else {
      await playFrom(state.currentIndex);
    }
  }

  async function stopPlayback() {
    if (hasNativeBridge) {
      await callNative('stop');
    } else {
      browserStop();
    }
  }

  // ---------------- 自然段渲染 & 屏幕中间行滑动定位 ----------------

  function appendWordSpans(container, text) {
    const regex = /([A-Za-z]+(?:['’-][A-Za-z]+)*)/g;
    let last = 0;
    let match;
    while ((match = regex.exec(text)) !== null) {
      if (match.index > last) {
        container.appendChild(document.createTextNode(text.slice(last, match.index)));
      }
      const span = document.createElement('span');
      span.className = 'en-word';
      span.dataset.word = match[1];
      span.textContent = match[1];
      container.appendChild(span);
      last = regex.lastIndex;
    }
    if (last < text.length) {
      container.appendChild(document.createTextNode(text.slice(last)));
    }
  }

  function renderDocument() {
    contentArea.innerHTML = '';
    const hasDocs = state.sentences.length > 0;
    editBtn.classList.toggle('hidden', !hasDocs);
    exportBtn.classList.toggle('hidden', !hasDocs);

    if (!hasDocs) {
      emptyState.classList.remove('hidden');
      contentArea.classList.add('hidden');
      centerGuide.classList.add('hidden');
      progressBadge.classList.add('hidden');
      updateHighlightAndUI(false);
      return;
    }

    emptyState.classList.add('hidden');
    contentArea.classList.remove('hidden');
    centerGuide.classList.remove('hidden');
    progressBadge.classList.remove('hidden');

    const frag = document.createDocumentFragment();
    for (const paraIndices of state.paragraphs) {
      const p = document.createElement('p');
      p.className = 'paragraph';

      paraIndices.forEach((idx, pos) => {
        const span = document.createElement('span');
        span.className = 'sentence';
        span.dataset.index = String(idx);
        appendWordSpans(span, state.sentences[idx]);
        p.appendChild(span);
        if (pos < paraIndices.length - 1) {
          p.appendChild(document.createTextNode(' '));
        }
      });

      frag.appendChild(p);
    }

    contentArea.appendChild(frag);
    updateHighlightAndUI(true);
  }

  function updateHighlightAndUI(shouldScroll) {
    const prev = contentArea.querySelector('.sentence.active');
    if (prev) prev.classList.remove('active');

    const total = state.sentences.length;
    if (total > 0) {
      const curr = contentArea.querySelector(`.sentence[data-index="${state.currentIndex}"]`);
      if (curr) {
        curr.classList.add('active');
        if (shouldScroll) {
          curr.scrollIntoView({ behavior: 'smooth', block: 'center' });
        }
      }
    }

    progressBadge.textContent = total > 0 ? `${state.currentIndex + 1} / ${total}` : '0 / 0';
    playPauseBtn.disabled = total === 0 || state.isEditing;
    stopBtn.disabled = total === 0 || state.status === 'idle' || state.isEditing;
    prevBtn.disabled = total === 0 || state.currentIndex <= 0 || state.isEditing;
    nextBtn.disabled = total === 0 || state.currentIndex >= total - 1 || state.isEditing;

    if (state.status === 'playing') {
      playPauseIcon.textContent = '⏸';
      playPauseLabel.textContent = '暂停';
    } else if (state.status === 'paused') {
      playPauseIcon.textContent = '▶';
      playPauseLabel.textContent = '继续';
    } else {
      playPauseIcon.textContent = '▶';
      playPauseLabel.textContent = '朗读';
    }

    readerContainer.classList.toggle('tap-enabled', state.status !== 'playing' && tapLookupToggle.checked);
  }

  function selectCenterSentenceOnScroll() {
    if (state.status === 'playing' || state.isEditing || state.sentences.length === 0) return;

    const cRect = readerContainer.getBoundingClientRect();
    const centerY = cRect.top + cRect.height / 2;
    const sentenceEls = contentArea.querySelectorAll('.sentence');

    let bestIdx = state.currentIndex;
    let bestDist = Infinity;

    for (const el of sentenceEls) {
      const r = el.getBoundingClientRect();
      if (r.bottom < cRect.top - 100 || r.top > cRect.bottom + 100) continue;
      let dist = 0;
      if (centerY < r.top) dist = r.top - centerY;
      else if (centerY > r.bottom) dist = centerY - r.bottom;
      else dist = Math.abs(centerY - (r.top + r.height / 2)) * 0.2;

      if (dist < bestDist) {
        bestDist = dist;
        bestIdx = Number(el.dataset.index);
      }
    }

    if (bestIdx !== state.currentIndex) {
      state.currentIndex = bestIdx;
      updateHighlightAndUI(false);
    }
  }

  readerContainer.addEventListener('scroll', () => {
    if (state.status === 'playing' || state.isEditing) return;
    if (state.scrollRaf) return;
    state.scrollRaf = requestAnimationFrame(() => {
      state.scrollRaf = null;
      selectCenterSentenceOnScroll();
    });
  });

  function loadTextContent(text, docName, isMarkdown, resumeIndex = 0, isExternalSynced = false) {
    exitEditorMode();
    state.docName = docName;
    state.rawText = text;
    state.isMarkdown = isMarkdown;
    state.isExternalSynced = isExternalSynced;

    const { paragraphs, sentences } = parseDocument(text, isMarkdown);
    state.paragraphs = paragraphs;
    state.sentences = sentences;
    state.currentIndex = Math.max(0, Math.min(resumeIndex, Math.max(0, sentences.length - 1)));
    state.status = resumeIndex > 0 && sentences.length > 0 ? 'paused' : 'idle';

    currentDocTitle.textContent = docName;
    statusText.textContent = isExternalSynced
      ? `已同步关联文件 · 共 ${sentences.length} 句`
      : `已加载 · 共 ${sentences.length} 句`;
    renderDocument();
  }

  // ---------------- 暂停时内联编辑笔记 ----------------

  async function enterEditorMode() {
    if (state.sentences.length === 0) return;
    if (state.status === 'playing') {
      await pausePlayback();
    }
    state.isEditing = true;
    contentArea.classList.add('hidden');
    centerGuide.classList.add('hidden');
    editorArea.classList.remove('hidden');
    editorTextarea.value = state.rawText;
    editorSyncHint.textContent = state.isExternalSynced
      ? '🔄 保存后将同步修改手机「文件」/ iCloud 原文件'
      : '💾 保存后将更新本地文档（可点 📤 导出）';
    updateHighlightAndUI(false);
  }

  function exitEditorMode() {
    state.isEditing = false;
    editorArea.classList.add('hidden');
    if (state.sentences.length > 0) {
      contentArea.classList.remove('hidden');
      centerGuide.classList.remove('hidden');
    }
    updateHighlightAndUI(false);
  }

  async function saveEditorChanges() {
    const newText = editorTextarea.value;
    if (hasNativeBridge && state.docName) {
      const res = await callNative('updateDocText', { name: state.docName, text: newText });
      if (res && res.syncedExternal) {
        state.isExternalSynced = true;
      }
    } else if (state.docName) {
      const raw = localStorage.getItem('ios_preview_docs_v1');
      const docs = raw ? JSON.parse(raw) : [];
      const next = docs.map((d) => (d.name === state.docName ? { ...d, text: newText } : d));
      localStorage.setItem('ios_preview_docs_v1', JSON.stringify(next));
    }
    loadTextContent(newText, state.docName || '未命名.txt', state.isMarkdown, state.currentIndex, state.isExternalSynced);
    statusText.textContent = state.isExternalSynced
      ? '✅ 已修改并同步写回原文件'
      : '✅ 已保存修改';
  }

  // ---------------- 睡眠定时（10-60分钟） ----------------

  function clearSleepTimerUI() {
    clearInterval(state.sleepInterval);
    state.sleepInterval = null;
    state.sleepEndTime = 0;
    state.sleepMinutes = 0;
    sleepTimerLabel.textContent = '🌙 定时';
    sleepTimerBtn.classList.remove('active');
    for (const opt of timerOptions) {
      opt.classList.toggle('active', Number(opt.dataset.minutes) === 0);
    }
  }

  function setSleepTimer(minutes) {
    clearInterval(state.sleepInterval);
    const mins = Number(minutes);
    if (hasNativeBridge) {
      callNative('setSleepTimer', { minutes: mins });
    }

    if (mins <= 0) {
      clearSleepTimerUI();
      closeAllSheets();
      return;
    }

    state.sleepMinutes = mins;
    state.sleepEndTime = Date.now() + mins * 60 * 1000;
    sleepTimerBtn.classList.add('active');
    for (const opt of timerOptions) {
      opt.classList.toggle('active', Number(opt.dataset.minutes) === mins);
    }

    const updateTick = () => {
      const remainMs = state.sleepEndTime - Date.now();
      if (remainMs <= 0) {
        clearSleepTimerUI();
        if (!hasNativeBridge) {
          browserStop();
          statusText.textContent = '🌙 睡眠定时已到，已自动停止';
        }
        return;
      }
      const totalSec = Math.ceil(remainMs / 1000);
      const m = String(Math.floor(totalSec / 60)).padStart(2, '0');
      const s = String(totalSec % 60).padStart(2, '0');
      sleepTimerLabel.textContent = `🌙 ${m}:${s}`;
    };

    updateTick();
    state.sleepInterval = setInterval(updateTick, 1000);
    closeAllSheets();
  }

  // ---------------- 轻触查词底部抽屉 ----------------

  async function speakWord(word) {
    if (hasNativeBridge) {
      await callNative('speakWord', { word, rate: Math.min(1.2, Math.max(0.7, state.rate)) });
    } else if ('speechSynthesis' in window) {
      window.speechSynthesis.cancel();
      const u = new SpeechSynthesisUtterance(word);
      u.lang = 'en-US';
      window.speechSynthesis.speak(u);
    }
  }

  async function handleWordTap(word) {
    if (state.status === 'playing' || state.isEditing || !tapLookupToggle.checked) return;
    state.activeWord = word;
    speakWord(word);

    sheetWord.textContent = word;
    sheetPhonetic.textContent = '';
    sheetSource.textContent = '';
    sheetMeanings.textContent = '正在查询有道词典...';
    sheetExamples.innerHTML = '';
    openSheet(wordSheet);

    let res = null;
    if (hasNativeBridge) {
      res = await callNative('lookupWord', { word });
    } else {
      res = {
        cached: false,
        entry: {
          word,
          phonetic: '/ˈsɑːmpl/',
          meanings: ['（电脑预览模式）真机安装后将直连有道词典并缓存到本地词库'],
          examples: [
            { en: `Tap "${word}" to hear pronunciation and see bilingual examples.`, zh: `轻触 "${word}" 即可听发音并查看双语例句。` },
          ],
        },
      };
    }

    if (state.activeWord !== word || !res || !res.entry) return;
    const entry = res.entry;
    sheetPhonetic.textContent = entry.phonetic || '';
    sheetSource.textContent = res.cached ? '本地词库' : '有道词典';
    sheetMeanings.innerHTML = '';
    for (const m of entry.meanings || ['暂无中文释义']) {
      const div = document.createElement('div');
      div.textContent = m;
      sheetMeanings.appendChild(div);
    }

    sheetExamples.innerHTML = '';
    for (const ex of (entry.examples || []).slice(0, 2)) {
      const item = document.createElement('div');
      item.innerHTML = `<div style="color:#edeae4">• ${escapeHtml(ex.en)}</div><div>${escapeHtml(ex.zh)}</div>`;
      sheetExamples.appendChild(item);
    }
    refreshVocabBadge();
  }

  function escapeHtml(str) {
    return String(str).replace(/[&<>"']/g, (ch) => ({
      '&': '&amp;',
      '<': '&lt;',
      '>': '&gt;',
      '"': '&quot;',
      "'": '&#39;',
    }[ch]));
  }

  // ---------------- 文档列表与单词复习抽屉 ----------------

  async function openDocsDrawer() {
    openSheet(docsSheet);
    docsList.innerHTML = '<div class="sheet-sub">正在读取本地文档...</div>';
    let docs = [];
    if (hasNativeBridge) {
      const res = await callNative('listDocs');
      docs = res?.docs || [];
    } else {
      const raw = localStorage.getItem('ios_preview_docs_v1');
      docs = raw ? JSON.parse(raw) : [];
    }

    docsList.innerHTML = '';
    if (docs.length === 0) {
      docsList.innerHTML = '<div class="sheet-sub">暂无保存文档，点击右上角 ＋ 导入 .txt / .md / .docx。</div>';
      return;
    }

    for (const doc of docs) {
      const card = document.createElement('div');
      card.className = `list-card${doc.name === state.docName ? ' active' : ''}`;
      const main = document.createElement('div');
      main.className = 'list-card-main';
      const syncTag = doc.isExternalSynced ? ' · 🔄已关联原文件' : '';
      main.innerHTML = `<div class="list-card-title">${escapeHtml(doc.name)}</div><div class="list-card-sub">${doc.currentIndex > 0 ? `上次读到第 ${doc.currentIndex + 1} 句` : '未开始'}${syncTag}</div>`;

      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'list-del-btn';
      delBtn.textContent = '×';
      delBtn.addEventListener('click', async (e) => {
        e.stopPropagation();
        if (hasNativeBridge) await callNative('deleteDoc', { name: doc.name });
        else {
          const filtered = docs.filter((d) => d.name !== doc.name);
          localStorage.setItem('ios_preview_docs_v1', JSON.stringify(filtered));
        }
        openDocsDrawer();
      });

      card.addEventListener('click', async () => {
        closeAllSheets();
        if (hasNativeBridge) {
          const data = await callNative('openDoc', { name: doc.name });
          if (data?.text != null) {
            loadTextContent(data.text, data.name, Boolean(data.isMarkdown), data.currentIndex || 0, Boolean(data.isExternalSynced));
          }
        } else {
          loadTextContent(doc.text, doc.name, Boolean(doc.isMarkdown), doc.currentIndex || 0, false);
        }
      });

      card.appendChild(main);
      card.appendChild(delBtn);
      docsList.appendChild(card);
    }
  }

  async function refreshVocabBadge() {
    if (!hasNativeBridge) return [];
    const res = await callNative('listVocab');
    const words = res?.words || [];
    vocabCountBadge.textContent = String(words.length);
    return words;
  }

  async function openVocabDrawer() {
    openSheet(vocabSheet);
    vocabList.innerHTML = '<div class="sheet-sub">正在加载缓存单词库...</div>';
    const words = hasNativeBridge
      ? await refreshVocabBadge()
      : [{ word: 'Intelligence', phonetic: '/ɪnˈtelɪdʒəns/', meanings: ['n. 智力，才智；智能'], examples: [{ en: 'There is no shelf life on intelligence.', zh: '智慧永不过期。' }], queryCount: 1 }];

    vocabList.innerHTML = '';
    if (words.length === 0) {
      vocabList.innerHTML = '<div class="sheet-sub">暂无缓存单词，暂停时轻触正文里的英文单词即可收录。</div>';
      return;
    }

    for (const item of words) {
      const card = document.createElement('div');
      card.className = 'vocab-card';

      const top = document.createElement('div');
      top.className = 'vocab-card-top';
      const wBtn = document.createElement('button');
      wBtn.type = 'button';
      wBtn.className = 'vocab-card-word';
      wBtn.textContent = `🔊 ${item.word}`;
      wBtn.addEventListener('click', () => speakWord(item.word));

      const ph = document.createElement('span');
      ph.className = 'sheet-phonetic';
      ph.textContent = item.phonetic || '';

      const cnt = document.createElement('span');
      cnt.className = 'sheet-phonetic';
      cnt.style.marginLeft = 'auto';
      cnt.textContent = `${item.queryCount || 1}次`;

      top.appendChild(wBtn);
      top.appendChild(ph);
      top.appendChild(cnt);

      const meanings = document.createElement('div');
      meanings.className = 'vocab-card-meanings';
      meanings.textContent = (item.meanings || []).join(' ｜ ');

      card.appendChild(top);
      card.appendChild(meanings);

      if (Array.isArray(item.examples) && item.examples.length > 0) {
        const exDiv = document.createElement('div');
        exDiv.className = 'vocab-card-examples';
        for (const ex of item.examples.slice(0, 2)) {
          const line = document.createElement('div');
          line.textContent = `${ex.en} — ${ex.zh}`;
          exDiv.appendChild(line);
        }
        card.appendChild(exDiv);
      }

      vocabList.appendChild(card);
    }
  }

  // ---------------- 苹果语音列表 ----------------

  window.__onNativeVoices = (payload) => {
    if (!payload) return;
    populateVoices(zhVoiceSelect, payload.zhVoices || [], payload.selectedZh);
    populateVoices(enVoiceSelect, payload.enVoices || [], payload.selectedEn);
  };

  function populateVoices(selectEl, voices, selectedId) {
    selectEl.innerHTML = '';
    if (voices.length === 0) {
      const opt = document.createElement('option');
      opt.value = '';
      opt.textContent = '系统默认语音';
      selectEl.appendChild(opt);
      return;
    }
    for (const v of voices) {
      const opt = document.createElement('option');
      opt.value = v.id;
      opt.textContent = v.label;
      selectEl.appendChild(opt);
    }
    if (selectedId) selectEl.value = selectedId;
  }

  // ---------------- 事件绑定 ----------------

  contentArea.addEventListener('click', (e) => {
    const wordEl = e.target.closest('.en-word');
    if (wordEl && wordEl.dataset.word) {
      handleWordTap(wordEl.dataset.word);
    }
  });

  importBtn.addEventListener('click', () => {
    if (hasNativeBridge) {
      callNative('pickExternalFile');
    } else {
      fileInput.click();
    }
  });

  fileInput.addEventListener('change', async (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    const ext = file.name.split('.').pop()?.toLowerCase() || '';
    if (ext !== 'txt' && ext !== 'md') {
      statusText.textContent = `电脑预览暂支持 .txt/.md；真机支持 .txt/.md/.docx`;
      return;
    }
    const text = await file.text();
    const raw = localStorage.getItem('ios_preview_docs_v1');
    const docs = raw ? JSON.parse(raw) : [];
    const next = [{ name: file.name, text, isMarkdown: ext === 'md', currentIndex: 0 }, ...docs.filter((d) => d.name !== file.name)];
    localStorage.setItem('ios_preview_docs_v1', JSON.stringify(next));
    loadTextContent(text, file.name, ext === 'md', 0, false);
    fileInput.value = '';
  });

  loadSampleBtn.addEventListener('click', () => {
    loadTextContent(SAMPLE_TEXT, '双语示例.txt', false, 0, false);
  });

  playPauseBtn.addEventListener('click', togglePlayPause);
  stopBtn.addEventListener('click', stopPlayback);
  prevBtn.addEventListener('click', () => playFrom(state.currentIndex - 1));
  nextBtn.addEventListener('click', () => playFrom(state.currentIndex + 1));

  editBtn.addEventListener('click', enterEditorMode);
  cancelEditBtn.addEventListener('click', exitEditorMode);
  saveEditBtn.addEventListener('click', saveEditorChanges);

  exportBtn.addEventListener('click', () => openSheet(exportSheet));
  for (const btn of exportOptions) {
    btn.addEventListener('click', async () => {
      const format = btn.dataset.format;
      closeAllSheets();
      if (hasNativeBridge) {
        await callNative('exportDoc', {
          name: state.docName || '未命名文档',
          text: state.rawText,
          format,
        });
      } else {
        const blob = new Blob([state.rawText], { type: 'text/plain;charset=utf-8' });
        const a = document.createElement('a');
        a.href = URL.createObjectURL(blob);
        a.download = `${(state.docName || '笔记').replace(/\.[^.]+$/, '')}.${format}`;
        a.click();
      }
    });
  }

  sleepTimerBtn.addEventListener('click', () => openSheet(timerSheet));
  for (const opt of timerOptions) {
    opt.addEventListener('click', () => setSleepTimer(opt.dataset.minutes));
  }

  function applySpeed(val) {
    state.rate = Number(Math.max(0.5, Math.min(2.0, Number(val))).toFixed(1));
    speedRange.value = String(state.rate);
    speedValue.textContent = `${state.rate.toFixed(1)}x`;
    for (const c of speedChips) c.classList.toggle('active', Number(c.dataset.speed) === state.rate);
    if (hasNativeBridge) callNative('setRate', { rate: state.rate });
  }

  speedRange.addEventListener('input', (e) => applySpeed(e.target.value));
  for (const c of speedChips) c.addEventListener('click', () => applySpeed(c.dataset.speed));

  docsDrawerBtn.addEventListener('click', openDocsDrawer);
  vocabBtn.addEventListener('click', openVocabDrawer);
  settingsBtn.addEventListener('click', () => openSheet(settingsSheet));

  sheetBackdrop.addEventListener('click', closeAllSheets);
  closeWordSheetBtn.addEventListener('click', closeAllSheets);
  closeDocsSheetBtn.addEventListener('click', closeAllSheets);
  closeVocabSheetBtn.addEventListener('click', closeAllSheets);
  closeSettingsSheetBtn.addEventListener('click', closeAllSheets);
  closeTimerSheetBtn.addEventListener('click', closeAllSheets);
  closeExportSheetBtn.addEventListener('click', closeAllSheets);

  sheetWordSpeakBtn.addEventListener('click', () => {
    if (state.activeWord) speakWord(state.activeWord);
  });

  zhVoiceSelect.addEventListener('change', () => {
    if (hasNativeBridge) callNative('setVoices', { zhId: zhVoiceSelect.value, enId: enVoiceSelect.value });
  });
  enVoiceSelect.addEventListener('change', () => {
    if (hasNativeBridge) callNative('setVoices', { zhId: zhVoiceSelect.value, enId: enVoiceSelect.value });
  });
  tapLookupToggle.addEventListener('change', () => updateHighlightAndUI(false));

  if (hasNativeBridge) {
    callNative('init');
  } else {
    populateVoices(zhVoiceSelect, [
      { id: 'edge:zh-CN-XiaoxiaoNeural', label: '✨ Edge 晓晓（温暖自然女声 · 推荐）' },
      { id: 'edge:zh-CN-YunxiNeural', label: '✨ Edge 云希（阳光自然男声）' },
      { id: 'preview-zh', label: '苹果本地 · Tingting（增强版 · 预览）' },
    ], 'edge:zh-CN-XiaoxiaoNeural');
    populateVoices(enVoiceSelect, [
      { id: 'edge:en-US-EmmaMultilingualNeural', label: '✨ Edge Emma（美式自然女声 · 推荐）' },
      { id: 'edge:en-US-AndrewMultilingualNeural', label: '✨ Edge Andrew（美式自然男声）' },
      { id: 'preview-en', label: '苹果本地 · Samantha（增强版 · 预览）' },
    ], 'edge:en-US-EmmaMultilingualNeural');
  }
})();
