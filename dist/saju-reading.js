import {ELEMENTS,validateSummary,balance,dominant} from './saju-core.js?v=20261201-saju';
import {getTeam} from './teams.js?v=20261024-member-records';
import {pickSajuPlayer,PLAYER_DATA_DATE} from './saju-players.js?v=20261201-saju-players';
const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const el=e=>ELEMENTS[e],tag=e=>`<span class="sj-element" data-element="${el(e).theme}">${el(e).name} ${el(e).han}</span>`,percent=n=>(n/10).toFixed(1)+'%';

// These are playful fan themes, not birth charts or predictions for baseball clubs.
const FAN_THEMES={
  kia:{short:'KIA',motto:'호랑이 기운으로, 마지막 아웃까지!',mission:'오늘 가장 힘차게 응원한 순간을 하나 기억해 보세요.'},
  samsung:{short:'삼성',motto:'사자처럼 당당하게, 오늘도 내 팀 편!',mission:'멋진 수비가 나오면 홈런만큼 크게 박수쳐 보세요.'},
  lg:{short:'LG',motto:'함께 맞춘 응원 박자, 두 배로 쌓이는 팬심!',mission:'함께 보는 친구와 가장 좋아하는 응원가를 나눠 보세요.'},
  doosan:{short:'두산',motto:'곰처럼 묵직한 팬심, 쉽게 식지 않는다!',mission:'눈에 잘 안 띄었던 선수의 좋은 플레이를 하나 찾아보세요.'},
  kt:{short:'KT',motto:'평범한 이닝도 마법처럼 즐기는 팬!',mission:'경기에서 가장 뜻밖이었던 장면을 친구와 골라 보세요.'},
  ssg:{short:'SSG',motto:'끝내기까지 마음을 싣는 팬심!',mission:'경기 초반과 후반, 팀 분위기가 달라진 순간을 찾아보세요.'},
  lotte:{short:'롯데',motto:'파도처럼 함께 일어서는 응원!',mission:'주변 팬들과 박수가 가장 잘 맞았던 순간을 챙겨 보세요.'},
  hanwha:{short:'한화',motto:'독수리처럼, 팬심은 다시 날아오른다!',mission:'아쉬웠던 경기에서도 잘한 장면 하나는 꼭 챙겨 보세요.'},
  nc:{short:'NC',motto:'공룡처럼 단단하게, 팬심은 오래오래!',mission:'새롭게 눈에 들어온 선수의 좋은 플레이를 하나 기록해 보세요.'},
  kiwoom:{short:'키움',motto:'다음 주인공을 먼저 알아보는 팬심!',mission:'오늘의 숨은 주인공을 골라 친구에게 이유를 말해 보세요.'}
};
const FAN_STYLES=[
  {title:'유망주 발견형',copy:'오늘 한 번의 실수보다 내일의 성장을 먼저 보는 팬이에요. 눈여겨본 선수가 활약하면 남몰래 뿌듯해지는 타입!',cheer:'좋아하는 선수의 작은 변화까지 알아보는 응원',mission:'응원할 선수 한 명을 정하고, 점수 외의 좋은 플레이도 찾아보세요.'},
  {title:'응원단 에너지형',copy:'득점 순간에 누구보다 먼저 반응하는 팬이에요. 신나는 응원과 함께할수록 야구 보는 재미가 커지는 타입!',cheer:'주변 사람까지 신나게 만드는 뜨거운 응원',mission:'좋아하는 응원가 한 곡을 함께 부르고, 쉬는 이닝에는 목도 쉬어 주세요.'},
  {title:'든든한 시즌 동행형',copy:'잘 풀리는 날도 아쉬운 날도 꾸준히 내 팀을 지키는 팬이에요. 같이 야구 보는 친구에게도 편안한 힘이 되는 타입!',cheer:'결과가 아쉬워도 팀 곁에 남는 든든한 응원',mission:'같이 보는 친구와 각자의 오늘의 선수를 한 명씩 골라 보세요.'},
  {title:'분석실 작전형',copy:'볼카운트와 수비 위치를 보면 다음 장면이 궁금해지는 팬이에요. 그냥 보는 것보다 관전 포인트가 있을 때 더 즐거운 타입!',cheer:'좋은 플레이의 이유까지 알아보는 똑똑한 응원',mission:'한 이닝만 투수와 타자의 수 싸움에 집중해 보세요. 예상이 틀려도 그게 야구죠!'},
  {title:'경기 흐름 탐정형',copy:'한 번의 안타보다 분위기가 바뀌는 순간을 잘 즐기는 팬이에요. 조용히 몰입하다 결정적인 장면에서 진심이 나오는 타입!',cheer:'경기 흐름을 느끼며 끝까지 몰입하는 응원',mission:'오늘 흐름을 바꾼 장면을 하나 골라 보세요. 친구의 답과 달라도 재미있어요.'}
];
const BALLPARK_ROUTINES=[
  '가진 소품 중 초록색이 있다면 가볍게 챙겨 보세요. 경기 전에는 선수 한 명의 오늘 관전 포인트를 정해 보세요.',
  '가진 소품 중 따뜻한 빨강이나 분홍색을 활용해 보세요. 좋은 플레이에는 짧고 힘찬 칭찬 한마디!',
  '가진 소품 중 부드러운 노란색을 활용해 보세요. 경기 시작 전 자리와 소지품을 정리하고 편안하게 관전해 보세요.',
  '가진 소품 중 흰색이나 은색을 활용해 보세요. 경기 뒤 가장 좋았던 장면을 한 줄로 정리해 보세요.',
  '가진 소품 중 파랑이나 남색을 활용해 보세요. 아쉬운 이닝에는 잠깐 숨을 고르고 다음 이닝을 새롭게 맞아 보세요.'
];
const EVERYDAY_ACTIVITIES=['새로운 것을 배우거나, 글을 쓰거나, 작은 계획을 세워보세요.','친구와 이야기하거나 사진·글로 생각을 표현해 보세요.','일정을 정리하거나 모임을 챙기고, 친구 사이의 의견을 맞춰보세요.','책상이나 기록을 정리하고, 문제를 차근차근 풀어보세요.','궁금한 것을 찾아보고, 조용히 책을 읽거나 생각을 정리해 보세요.'];
export function baseballReading(summary,teamId){
  const s=validateSummary(summary),team=getTeam(teamId),theme=team&&FAN_THEMES[team.id],style=FAN_STYLES[dominant(s)],b=balance(s);
  return {team,style,player:pickSajuPlayer(s,teamId),element:dominant(s),useful:b.useful,headline:team?`${team.name}와 함께하는 2027 시즌`:'야구와 함께하는 나의 2027 시즌',motto:theme?.motto||'오늘도 좋아하는 야구와 함께!',fanLine:theme?`${theme.short} 팬심을 담아, ${style.cheer}!`:style.cheer,teamMission:theme?.mission||'오늘 기억에 남은 좋은 플레이를 하나 골라 보세요.',energy:s.yin<=2?'득점 순간엔 벌떡! 신나게 응원하되 함께 보는 사람과 박자도 맞춰 주세요.':s.yin>=6?'조용히 봐도 팬심은 진심! 편한 방식으로 몰입하고, 반가운 장면은 친구와 나눠 보세요.':'응원할 땐 확실하게, 쉴 땐 여유롭게! 경기 분위기에 맞춰 나만의 속도로 즐겨 보세요.',routine:BALLPARK_ROUTINES[b.useful]};
}
export function baseballMarkup(summary,teamId){
  const r=baseballReading(summary,teamId);
  return `<section class="sj-baseball" data-element="${el(r.element).theme}" aria-labelledby="sj-baseball-title">
    <header class="sj-baseball-heading"><div><p class="sj-kicker">재미로 보는 야구 운세</p><h2 id="sj-baseball-title">${esc(r.headline)}</h2><p>${esc(r.motto)}</p></div>${r.team?`<img src="${r.team.logo}" alt="${esc(r.team.name)} 로고" width="64" height="64" decoding="async">`:''}</header>
    <div class="sj-baseball-grid">
      <article class="sj-player-card"><span class="sj-baseball-label">나의 응원 선수</span><h3>${r.player?esc(r.player.name):'응원 구단을 확인해 주세요'}</h3>${r.player?`<p class="sj-player-meta">${esc(r.team.name)} · ${esc(r.player.position)}</p><p>${esc(r.player.reason)}</p><a class="sj-player-source" href="${r.player.source}" target="_blank" rel="noopener noreferrer">KBO 선수 기록 보기</a>`:'<p>회원 정보에 응원 구단이 있으면 그 팀의 실제 선수를 추천해 드려요.</p>'}<p class="sj-baseball-aside">${r.energy}</p></article>
      <article><span class="sj-baseball-label">응원 구단과 나의 케미</span><h3>내 팀에 힘을 보내는 방법</h3><p>${esc(r.fanLine)}</p><p class="sj-baseball-aside">${esc(r.teamMission)}</p></article>
      <article><span class="sj-baseball-label">올해의 직관 미션</span><h3>승패 말고, 이런 재미도!</h3><p>${r.style.mission}</p></article>
      <article data-element="${el(r.useful).theme}"><span class="sj-baseball-label">나만의 야구장 루틴</span><h3>${el(r.useful).name}의 기운을 살짝 더해요</h3><p>${r.routine}</p></article>
    </div><p class="sj-small sj-baseball-note">나의 오행과 관전 스타일을 연결한 재미용 추천이에요.</p><p class="sj-small sj-player-date">선수 정보: ${PLAYER_DATA_DATE.replaceAll('-','.')} 확인 · 2026시즌과 확정 이적 기준</p>
  </section>`;
}
export function relationshipLabel(r){return r.kind==='support'?'서로 힘이 되는 사이':r.kind==='similar'?(r.label.startsWith('잘')?'마음이 잘 통하는 사이':'닮아서 더 이해가 필요한 사이'):r.kind==='balance'?'서로 부족한 점을 채우는 사이':'다르지만 맞춰갈 수 있는 사이';}
function polarityCopy(s){const y=8-s.yin;return y>=6?'밖으로 표현하고 먼저 움직이는 힘이 많은 편이에요. 시작을 잘하는 만큼, 결정하기 전에 한 번 더 생각하는 여유를 가져보세요.':s.yin>=6?'차분하게 살피고 깊이 생각하는 힘이 많은 편이에요. 충분히 생각한 뒤 작은 행동 하나로 옮겨보면 좋아요.':y>s.yin?'생각을 표현하고 새로운 일을 시도하는 쪽에 조금 더 가까워요. 시작하는 힘에 차분하게 돌아보는 시간을 더해보세요.':s.yin>y?'먼저 관찰하고 생각을 정리하는 쪽에 조금 더 가까워요. 마음속 생각을 편한 사람과 나누면 장점이 더 잘 드러나요.':'밖으로 표현하는 힘과 안으로 생각하는 힘이 고르게 있어요. 상황에 맞게 앞서 움직이기도, 한발 물러서기도 좋은 편이에요.';}
const role=(day,e)=>['나답게 움직이고 함께하기','생각을 표현하고 결과 만들기','계획을 실행하고 생활 챙기기','약속을 지키고 책임 다하기','배우고 쉬면서 힘 채우기'][(e-day+5)%5];
function annual(s,b){const helpful=[b.useful,b.helpful].filter(e=>[1,2].includes(e));return `<section class="sj-year-card"><div><p class="sj-kicker">2027년, 나에게 어떤 해일까?</p><h2>${helpful.length?'필요한 힘을 일상에서 꺼내 쓰는 해':'서두르지 않고 나의 균형을 찾는 해'}</h2><p>2027년은 사주에서 <strong>따뜻한 불과 단단한 흙의 기운</strong>으로 읽어요. 나에게는 <strong>${role(s.dayElement,1)}</strong>, <strong>${role(s.dayElement,2)}</strong>가 올해의 키워드예요.</p><p>${helpful.length?`${helpful.map(e=>el(e).name).join('·')} 기운은 올해 도움이 되는 쪽으로 봤어요. 말로 나누고, 계획을 정리하고, 작은 일부터 실천해 보세요.`:`무조건 더 바쁘게 움직이기보다는 ${el(b.useful).name}의 방식으로 내게 필요한 여유를 만들어 보세요.`}</p><small>사주에서 새해의 시작은 입춘이에요. 이 풀이는 2027년 2월 4일 입춘 이후를 기준으로 해요.</small></div><div class="sj-year-seal" aria-hidden="true">丁<br>未</div></section>`;}
const strengthCopy=b=>b.strength==='신강'?'내 힘이 강한 편':b.strength==='신약'?'도움을 채우면 좋은 편':'균형이 좋은 편';
export function sajuFortuneMarkup(summary,name='회원',teamId=null){
  const s=validateSummary(summary),b=balance(s),d=el(s.dayElement),main=el(dominant(s)),missing=ELEMENTS.filter((_,i)=>s.counts[i]===0&&s.power[i]===0).map(e=>e.name),strong=ELEMENTS.filter((_,i)=>s.power[i]>=300).map(e=>e.name),weak=ELEMENTS.filter((_,i)=>s.power[i]>0&&s.power[i]<=100).map(e=>e.name);
  return `<div class="sj-report" data-element="${d.theme}">
    <header class="sj-personal"><div><p class="sj-kicker">나의 2027년 운세</p><h2>${esc(name)}님의 기운 이야기</h2><p>나를 나타내는 기운 ${tag(s.dayElement)} <span>${d.keyword}</span></p></div><div class="sj-personal-seal" aria-hidden="true">${d.han}</div></header>
    ${annual(s,b)}${baseballMarkup(s,teamId)}
    <section class="sj-section"><div class="sj-section-heading"><h2>나는 어떤 에너지를 가졌을까?</h2><span>음과 양, 8글자로 보기</span></div>
      <div class="sj-polarity"><div class="sj-polarity-ring" style="--sj-yang:${(8-s.yin)/8*100}%" role="img" aria-label="음 ${s.yin}개, 양 ${8-s.yin}개"><span>음양</span></div><div class="sj-polarity-counts"><p><span>음 · 생각하는 힘</span><strong>${s.yin}<small>개</small></strong></p><p><span>양 · 표현하는 힘</span><strong>${8-s.yin}<small>개</small></strong></p></div></div><p>${polarityCopy(s)}</p>
    </section>
    <section class="sj-section"><div class="sj-section-heading"><h2>나의 다섯 가지 기운</h2><span>목 · 화 · 토 · 금 · 수</span></div><p class="sj-section-intro">오행은 나의 기운을 나무·불·흙·금속·물, 다섯 가지로 나눠 보는 방법이에요.</p>
      <div class="sj-count-grid">${ELEMENTS.map((e,i)=>`<div data-element="${e.theme}"><span>${e.name} ${e.han}</span><strong>${s.counts[i]}<small>개</small></strong></div>`).join('')}</div>
      <div class="sj-table-wrap"><table class="sj-distribution"><thead><tr><th scope="col">기운</th><th scope="col">숨은 기운·계절까지 반영</th><th scope="col">어떤 편일까?</th></tr></thead><tbody>${ELEMENTS.map((e,i)=>`<tr data-element="${e.theme}"><th scope="row">${tag(i)}</th><td><div class="sj-power"><span style="width:${s.power[i]/10}%"></span></div><strong>${percent(s.power[i])}</strong></td><td>${s.power[i]===0?'없는 기운':s.counts[i]===0?'숨은 기운에 있어요':s.power[i]>=300?'많은 편':s.power[i]<=100?'적은 편':'보통'}</td></tr>`).join('')}</tbody></table></div>
      <p>가장 눈에 띄는 기운은 <strong>${main.name}(${main.han})</strong> 쪽이에요.${strong.length?' '+strong.join('·')+'의 특징이 잘 드러나는 편이에요.':''}${weak.length?' '+weak.join('·')+'의 기운은 적은 편이에요.':''}${missing.length?' '+missing.join('·')+'은 숨은 기운까지 살펴봐도 없어요.':' 숨은 기운까지 보면 다섯 가지가 모두 있어요.'}</p><p class="sj-small">위의 개수는 사주 8글자를 센 값이에요. 아래 비율은 글자 속에 숨은 기운과 태어난 계절도 함께 계산한 값이라 차이가 날 수 있어요.</p>
    </section>
    <section class="sj-section"><div class="sj-section-heading"><h2>내 기운의 균형은 어떨까?</h2><span>나를 돕는 힘 살펴보기</span></div>
      <div class="sj-strength"><div><span>나를 돕는 기운의 비중</span><strong>${percent(b.support)}</strong></div><div><span>내 기운의 균형</span><strong class="sj-strength-label">${strengthCopy(b)}</strong></div></div>
      <dl class="sj-evidence"><div><dt>태어난 계절</dt><dd>${s.monthSupport?'태어난 달의 기운이 나를 받쳐주는 쪽이에요.':'태어난 달의 기운이 나를 직접 받쳐주는 쪽은 아니에요.'}</dd></div><div><dt>내 기운의 뿌리</dt><dd>나와 같은 기운이 숨은 곳은 ${s.roots}곳이에요. ${s.roots?'나를 받쳐주는 바탕으로 봐요.':'스스로 힘을 채우는 시간을 챙기면 좋아요.'}</dd></div><div><dt>주변의 도움</dt><dd>주변의 큰 기운 3개 중 ${s.stemSupport}개가 나와 같거나 나에게 힘을 보태는 쪽이에요.</dd></div></dl>
      <aside class="sj-balance-note" aria-label="내 기운 균형 요약"><span>내 기운 균형 요약</span><p><mark>${b.strength==='신강'?'나를 받쳐주는 힘이 많은 편이에요. 힘을 더 쌓기보다 표현하고 나누면서 결과로 이어보세요.':b.strength==='신약'?'혼자 밀어붙이기보다 배우고 쉬면서 도움을 채우면 좋아요. 충분히 준비하고 내 속도를 지키는 데 초점을 맞춰보세요.':'나를 돕는 힘과 밖으로 쓰는 힘이 비교적 고르게 있어요. 어느 한쪽에 치우치기보다 지금의 균형을 이어가 보세요.'}</mark></p></aside>
    </section>
    <section class="sj-section"><div class="sj-section-heading"><h2>어떤 기운을 더하면 좋을까?</h2><span>많고 적음을 함께 살펴봐요</span></div>
      <div class="sj-cycle" aria-label="목에서 화, 토, 금, 수를 거쳐 목으로 이어지는 기운">${ELEMENTS.map((_,i)=>tag(i)).join('<span aria-hidden="true">·</span>')}</div><p>기운은 서로 힘을 보태기도 하고, 너무 강해지지 않게 조절하기도 해요. 단순히 없는 기운을 채우기보다는 나에게 필요한 균형을 찾는 것이 중요해요.</p>
      <div class="sj-useful"><div><span>가장 필요한 기운</span>${tag(b.useful)}</div><div><span>함께하면 좋은 기운</span>${tag(b.helpful)}</div><div><span>넘치지 않게 조절할 기운</span>${tag(b.caution)}</div></div><p>${el(b.useful).name} 기운은 나의 균형을 돕는 첫 번째 방향, ${el(b.helpful).name} 기운은 그다음으로 살펴볼 방향이에요. ${el(b.caution).name} 기운은 무조건 피하기보다 너무 한쪽으로 쏠리지 않게 살펴보세요.</p>
      <details class="sj-connections"><summary>내 기운끼리는 어떻게 이어질까?</summary><p>힘을 모으는 연결과 서로 다른 방향으로 움직이는 연결을 함께 세었어요. 서로 부딪치는 기운이 있다고 나쁜 일이 생긴다는 뜻은 아니에요.</p><div class="sj-links">${[['combine','두 기운의 만남'],['clash','반대 방향의 움직임'],['punish','조절이 필요한 연결'],['harm','엇갈리는 연결'],['trine','세 기운의 어울림'],['meeting','같은 계절의 모임'],['stemCombine','겉기운의 만남'],['stemClash','겉기운의 맞섬']].map(([k,label])=>`<span>${label}<strong>${s.links[k]}</strong></span>`).join('')}</div></details>
    </section>
    <section class="sj-section sj-lifestyle" data-element="${el(b.useful).theme}"><div class="sj-section-heading"><h2>일상에서는 이렇게 해봐요</h2><span>${el(b.useful).name}의 기운 가볍게 더하기</span></div>
      <dl class="sj-evidence"><div><dt>색상</dt><dd>${el(b.useful).color} 계열을 옷이나 작은 소품에 활용해 보세요.</dd></div><div><dt>공간</dt><dd>전통적으로 ${el(b.useful).direction}과 연결해요. 내 공간을 가볍게 살펴보는 재미로 즐겨보세요.</dd></div><div><dt>잘 맞는 활동</dt><dd>${EVERYDAY_ACTIVITIES[b.useful]}</dd></div><div><dt>생활 습관</dt><dd>${el(b.useful).habit}</dd></div><div><dt>식사와 휴식</dt><dd>${el(b.useful).food}</dd></div></dl><p class="sj-small">식사·휴식 제안은 생활 속 아이디어예요. 건강 상태를 진단하거나 치료하는 내용은 아니에요.</p>
    </section>
    <details class="sj-method"><summary>자세한 계산 방법과 개인정보 안내</summary>
      <p>양력 생년월일과 한국 표준시(UTC+9)로 계산해요. 해와 달의 기운은 절기가 바뀌는 시각을, 날짜는 자정(00시)을, 시각은 밤 11시부터 시작되는 자시를 기준으로 해요. 출생지의 실제 태양 시각과 과거 서머타임은 따로 보정하지 않아요. 역법 라이브러리의 기본 방식(sect 2)을 사용해요.</p>
      <p>사주 8글자는 각각 1개로 세어요. 숨은 기운(지장간)은 1개면 1, 2개면 0.7·0.3, 3개면 0.6·0.3·0.1로 나누고, 태어난 달은 1.5배로 반영해요. 계절에 따른 강약(왕·상·휴·수·사)은 1.5·1.2·1.0·0.8·0.6으로 계산해요.</p>
      <p>나를 나타내는 기운을 ‘일간’, 계절·뿌리·주변에서 받는 도움을 ‘득령·득지·득세’라고 불러요. 나를 돕는 기운이 60% 이상이면 신강, 40% 이하면 신약, 그 사이는 중화로 나눠요. 화면에서는 이를 쉬운 말로 풀어 썼어요.</p>
      <p>가장 필요한 기운은 용신, 함께하면 좋은 기운은 희신, 넘치지 않게 조절할 기운은 기신에 해당해요. 강약과 분포의 차이를 줄이는 참고 모형(억부법)이며, 전문 감정을 대신하지 않아요. 특별한 사주 구조나 긴 인생 주기(대운)까지 판단하지는 않고, 해석 방식에 따라 풀이가 달라질 수 있어요.</p>
      <p>생년월일시와 사주 원국 8글자는 서버로 보내거나 보관하지 않아요. 다시 볼 때 필요한 음양·오행 요약과 연결 개수만 별도로 저장해요. 야구 운세는 이 요약과 현재 응원 구단으로 만들며, 추가 정보는 저장하지 않아요. 응원 선수는 내게 두드러지는 기운과 관전 방식으로 구단별 추천 후보 5명 중 한 명을 골라요. 선수 소속은 2026시즌 KBO 공식 선수 정보와 확정 이적을 확인했으며, 계약이 정해지지 않은 FA 선수는 후보에서 제외했어요.</p>
      <p><a href="https://github.com/6tail/lunar-javascript" target="_blank" rel="noopener noreferrer">역법 라이브러리</a> · <a href="https://astro.kasi.re.kr/kor/life/post/calendarData?search_year=2027" target="_blank" rel="noopener noreferrer">한국천문연구원 2027 달력자료</a></p>
    </details>
  </div>`;
}
