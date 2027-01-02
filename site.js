'use strict';
const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const icon = (name) => `<svg class="ic" aria-hidden="true"><use href="#i-${name}"/></svg>`;

// Navigation follows the section under the sticky header, including short sections.
const nav = $('#main-nav');
const toggle = $('.menu-toggle');
const links = $$('a', nav);
const sections = links.map((link) => $(link.hash));
function setMenu(open) {
  nav.classList.toggle('open', open);
  toggle.setAttribute('aria-expanded', String(open));
  toggle.setAttribute('aria-label', open ? '收起导航' : '展开导航');
}
toggle.addEventListener('click', () => setMenu(!nav.classList.contains('open')));
document.addEventListener('click', (event) => {
  if (!toggle.contains(event.target) && nav.classList.contains('open')) setMenu(false);
});
document.addEventListener('keydown', (event) => {
  if (event.key === 'Escape' && nav.classList.contains('open')) {
    setMenu(false);
    toggle.focus();
  }
});
const media = matchMedia('(max-width: 760px)');
media.addEventListener('change', () => setMenu(false));
let activeIndex = -1;
function updateNav() {
  const top = $('.topbar').offsetHeight + 40;
  let index = 0;
  for (const [i, section] of sections.entries()) {
    if (section.getBoundingClientRect().top <= top) index = i;
  }
  if (window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 3)
    index = sections.length - 1;
  if (index === activeIndex) return;
  links.forEach((item, i) => {
    if (i === index) item.setAttribute('aria-current', 'location');
    else item.removeAttribute('aria-current');
  });
  activeIndex = index;
}
addEventListener('scroll', updateNav, { passive: true });
addEventListener('resize', updateNav);
addEventListener('load', updateNav);

function show(panel) {
  const previous = $('dialog[open]');
  if (previous && previous !== panel) previous.close();
  if (!panel.open) panel.showModal();
  panel.scrollTop = 0;
}
for (const panel of $$('dialog')) {
  $('[data-close]', panel).addEventListener('click', () => panel.close());
  let fromOutside = false;
  function outside(e) {
    const box = panel.getBoundingClientRect();
    return e.clientX < box.left || e.clientX > box.right || e.clientY < box.top || e.clientY > box.bottom;
  }
  panel.addEventListener('pointerdown', (e) => {
    fromOutside = outside(e);
  });
  panel.addEventListener('click', (e) => {
    if (e.target === panel && fromOutside && outside(e)) panel.close();
    fromOutside = false;
  });
}

function selectPlatform(os) {
  $$('[data-os]').forEach((button) => button.setAttribute('aria-pressed', String(os === button.dataset.os)));
  $$('[data-files]').forEach((group) => {
    group.hidden = os !== group.dataset.files;
  });
}
selectPlatform(/windows/i.test(navigator.userAgent) ? 'windows' : 'android');
$$('[data-os]').forEach((button) =>
  button.addEventListener('click', () => selectPlatform(button.dataset.os)),
);
$$('[data-download]').forEach((button) => button.addEventListener('click', () => show($('#download'))));

// Preview images were rendered from the app with a sample library.
const styles = {
  swiss: ['瑞士精密', 'phone-home'],
  paper: ['温暖纸品', 'phone-paper'],
  telemetry: ['精密仪表', 'phone-dark'],
};
// The old screen stays over the incoming one until its pixels are decoded.
// Each frame owns at most one wipe, even when switching styles rapidly.
function swapScreen(img, src, alt) {
  const glass = img.parentElement;
  const previous = $('.wipe', glass);
  const animate = img.animate && !matchMedia('(prefers-reduced-motion: reduce)').matches;
  let cover;
  if (animate && img.naturalWidth) {
    cover = document.createElement('i');
    cover.className = 'wipe';
    cover.style.backgroundImage = `url("${img.currentSrc || img.src}")`;
    glass.append(cover);
  }
  previous?.remove();
  img.alt = alt;
  img.src = src;
  if (!cover) return;
  img
    .decode()
    .then(() => {
      if (!cover.isConnected) return;
      const wipe = cover.animate([{ clipPath: 'inset(0 0 0 0)' }, { clipPath: 'inset(0 0 0 100%)' }], {
        duration: 515,
        delay: glass.closest('.mobile') ? 85 : 0,
        easing: 'cubic-bezier(.65,0,.18,1)',
        fill: 'both',
      });
      wipe.onfinish = () => cover.remove();
    })
    .catch(() => cover.remove());
}
for (const button of $$('[data-style]')) {
  button.addEventListener('click', () => {
    if (button.getAttribute('aria-pressed') === 'true') return;
    const key = button.dataset.style;
    const [name, phone] = styles[key];
    for (const item of $$('[data-style]')) item.setAttribute('aria-pressed', String(item === button));
    swapScreen($('.desktop img'), `assets/screens/${key}.webp`, `${name} · 宽屏书架`);
    swapScreen($('.mobile img'), `assets/screens/${phone}.webp`, `${name} · 手机书架`);
  });
}
for (const frame of $$('[data-enlarge]')) {
  frame.addEventListener('click', () => {
    const image = $('img', frame);
    const zoom = $('#lightbox img');
    zoom.src = image.src;
    zoom.alt = image.alt;
    show($('#lightbox'));
  });
}
const guides = {
  import: {
    title: '试题导入',
    intro: '猫卷只提取文档里已有的试题，不会根据课件或笔记自动出题。',
    steps: [
      '打开「开始 → 导入题库」，选择包含试题的 DOCX（原生提取内嵌配图与 Word 公式）或 PDF（支持标准本地、整页视觉与智谱/MinerU/Mistral/自定义多通道在线解析，含公式乱码检测）。',
      '零门槛体验可点「一键导入示例题库」，直接加载覆盖全部 10 大原生题型的 19 题试验场。',
      '不用 AI 也可以：使用内置 14 题离线模板（Excel / CSV / Word，支持 Word 多行续写）或猫卷导出的 JSON 题库直接入库。',
    ],
  },
  answer: {
    title: '解析与多模态判分',
    intro: '本地解析与 AI 解析合二为一，权威教辅体例讲解，也支持手写草稿与拍照判分。',
    steps: [
      '在「设置 → AI 接口」配置自己的 API Key（零抽成，支持本地 Ollama），并可按需开启「独立视觉模型」走双阶段识图转写与判分。',
      '答题后点统一的「解析」按钮：优先展示本地解析，没有本地解析再调 AI 讲解（完整渲染多行 LaTeX 公式与矩阵），支持自定义提示词、多轮追问与发起刷题「打乱选项排序」防背字母。',
      '计算与主观题可提交反相白底草稿图或系统相机拍纸质草稿，支持「即时判分」或「结算统一判分」。',
    ],
  },
  review: {
    title: '错题与笔记',
    intro: 'FSRS 间隔重复科学排期，搭配近 24 小时速刷与自带作答图的 Markdown 笔记本。',
    steps: [
      '在「开始」打开错题本，按题库/知识点复习到期错题，或切到「近 24h 错题」不受排期限制一键回炉。',
      '答题页侧滑打开 Markdown 笔记本（桌面端按 N 键），默认附带本作答图与完整原题快照（删题后标注「原题已归档」）。',
      '在「我的 → 我的笔记」一键导出标准 Obsidian 仓库，自动打包 attachments/ 图片附件并重写相对路径。',
    ],
  },
  stats: {
    title: '高数、RTL 与统计',
    intro: '面向理工、医学与多语言备考的原生作答体验与清晰的学习趋势记录。',
    steps: [
      '计算题内置 3 页滑动公式键盘与真堆叠预览；复杂二维矩阵推导题自动切换主观采分核对面板，支持无痕「跳过本题」。',
      '自动识别阿拉伯语、希伯来语、波斯语等语言并切换 RTL 排版，修正混排数字/时间（如 21:00）语序。',
      '在「统计」查看本周、本月与全部记录的年度热力图、双轴趋势图和知识点正确率排行；开启假期模式可冻结连击。',
    ],
  },
};
for (const tile of $$('[data-feature]')) {
  tile.addEventListener('click', () => {
    const key = tile.dataset.feature;
    const guide = guides[key];
    $('#detail-title').textContent = guide.title;
    $('.detail-copy p').textContent = guide.intro;
    $('.detail-copy ol').replaceChildren(
      ...guide.steps.map((step) => {
        const item = document.createElement('li');
        item.textContent = step;
        return item;
      }),
    );
    $('#detail-shot').src = `assets/screens/${key}.webp`;
    $('#detail-shot').alt = `猫卷 ${guide.title}界面示例`;
    show($('#detail'));
  });
}

// This tiny practice session stays in memory. Its download uses the app's JSON import format.
// prettier-ignore
const questions = [
  {title:'「落霞与孤鹜齐飞，秋水共长天一色」出自哪篇作品？', options:['《岳阳楼记》','《滕王阁序》','《醉翁亭记》','《赤壁赋》'], correct_answer:'B', analysis:'这两句出自王勃的《滕王阁序》。上句写落霞与孤鹜相映，下句写秋水与长天相接。', knowledge_point:'唐代散文', question_type:'single_choice'},
  {title:'「海上生明月，天涯共此时」的作者是谁？', options:['张九龄','李白','杜甫','王维'], correct_answer:'A', analysis:'这两句是张九龄《望月怀远》的开篇。诗人从眼前的海上明月，想到远方的人也在望月。', knowledge_point:'唐诗', question_type:'single_choice'},
  {title:'苏轼《题西林壁》中，「不识庐山真面目」的下一句是？', options:['轻舟已过万重山','山重水复疑无路','只缘身在此山中','会当凌绝顶'], correct_answer:'C', analysis:'「只缘身在此山中」点明原因：身在庐山之中，只能看到局部，难以看清山的全貌。', knowledge_point:'宋诗', question_type:'single_choice'}
];
const quiz = $('#quiz'),
  quizBody = $('#quiz-body');
const all = questions.map((_, i) => i);
let round = [],
  position = 0,
  mistakes = [],
  isRetry = false;
const sampleLink = '<a href="downloads/maojuan-sample.json" download="猫卷·古诗文三题.json">下载示例题库</a>';
function startQuiz(indices = all) {
  isRetry = indices !== all;
  round = [...indices];
  position = 0;
  mistakes = [];
  renderQuestion();
  show(quiz);
  $('.question', quiz).focus({ preventScroll: true });
}
function renderQuestion() {
  const q = questions[round[position]];
  quizBody.innerHTML = `
    <div class="quiz-top"><b>${isRetry ? '错题重练' : '在线试刷'}</b>古诗文 · 单选题　${position + 1} / ${round.length}</div>
    <div class="progress">${round.map((_, i) => `<i class="${i <= position ? 'filled' : ''}"></i>`).join('')}</div>
    <h2 class="question" tabindex="-1">${q.title}</h2>
    <div class="answers">${q.options.map((text, i) => `<button class="answer" data-letter="${'ABCD'[i]}"><b>${'ABCD'[i]}</b>${text}</button>`).join('')}</div>
    <div class="feedback">选一个答案，即可查看解析。</div>
    <div class="quiz-bottom">${sampleLink}</div>`;
  $$('.answer', quiz).forEach((answer) =>
    answer.addEventListener('click', () => {
      const correct = answer.dataset.letter === q.correct_answer;
      if (!correct) mistakes.push(round[position]);
      for (const choice of $$('.answer', quiz)) {
        choice.disabled = true;
        if (choice.dataset.letter === q.correct_answer) {
          choice.classList.add('good');
          choice.insertAdjacentHTML('beforeend', icon('tick'));
        } else if (choice === answer) {
          choice.classList.add('wrong');
          choice.insertAdjacentHTML('beforeend', icon('close'));
        }
      }
      $('.feedback', quiz).innerHTML =
        `<strong>${correct ? '答对了！' : '正确答案：' + q.correct_answer}</strong>${q.analysis}`;
      $('.quiz-bottom', quiz).insertAdjacentHTML(
        'beforeend',
        `<button class="btn primary next">${position + 1 === round.length ? '查看结果' : '下一题'}${icon('next')}</button>`,
      );
      const next = $('.next', quiz);
      next.addEventListener('click', () => {
        position++;
        if (position < round.length) renderQuestion();
        else finishQuiz();
        quiz.scrollTop = 0;
        $('.question', quiz).focus({ preventScroll: true });
      });
      next.focus({ preventScroll: true });
      if (next.getBoundingClientRect().bottom > quiz.getBoundingClientRect().bottom)
        quiz.scrollTop = quiz.scrollHeight;
    }),
  );
}
function finishQuiz() {
  const total = round.length,
    count = total - mistakes.length;
  quizBody.innerHTML = `<div class="section-label">练习完成</div>
    <p class="score">${count} <span>/ ${total}</span></p>
    <h2 class="question" tabindex="-1">${mistakes.length ? '再练练刚才的错题？' : '这轮全答对了！'}</h2>
    <p class="result-copy">${mistakes.length ? `还有 ${mistakes.length} 道错题，重练时只会出现这几道。` : '把示例题库导入猫卷，试试错题复习和手写批注。'}</p>
    <div class="result-actions"><button class="btn primary retry">${icon('retry')}${mistakes.length ? '重练错题' : '再刷一轮'}</button><button class="btn outline get-app">下载猫卷</button></div>
    <div class="quiz-bottom">${sampleLink}</div>`;
  $('.retry', quiz).addEventListener('click', () => startQuiz(mistakes.length ? mistakes : all));
  $('.get-app', quiz).addEventListener('click', () => show($('#download')));
}
$$('[data-quiz]').forEach((button) => button.addEventListener('click', () => startQuiz()));
