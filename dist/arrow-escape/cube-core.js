export const RULES=Object.freeze({version:2,width:15,height:15,faces:6,count:180,lives:5,faceCounts:Object.freeze([30,30,30,30,30,30]),minCells:165,maxCells:186,minFree:5,maxFree:8,minDepth:8,maxDepth:16,minEdges:50,maxEdges:85,minTurns:60,maxTurns:95});
export const FACE_NAMES=Object.freeze(['앞','오른쪽','뒤','왼쪽','위','아래']);
const D=[[0,-1],[1,0],[0,1],[-1,0]],xy=(n,w)=>[n%w,Math.floor(n/w)],inside=(x,y,w,h)=>x>=0&&y>=0&&x<w&&y<h;
export function rngFrom(seed){let x=seed>>>0;return()=>{x=(Math.imul(x,1664525)+1013904223)>>>0;return x/4294967296;};}
export function direction(cells,w){const a=xy(cells.at(-2),w),b=xy(cells.at(-1),w);return[b[0]-a[0],b[1]-a[1]];}
function ray(cells,w,h){const[dx,dy]=direction(cells,w),[hx,hy]=xy(cells.at(-1),w),out=[];for(let x=hx+dx,y=hy+dy;inside(x,y,w,h);x+=dx,y+=dy)out.push(y*w+x);return out;}
export function analyzeBoard(board){
 const{width:w,height:h,arrows}=board,n=arrows.length,owners=Array(w*h*board.faces).fill(-1);for(const a of arrows)for(const c of a.cells)owners[a.face*w*h+c]=a.id;
 const blockers=arrows.map(a=>[...new Set(ray(a.cells,w,h).map(c=>owners[a.face*w*h+c]).filter(id=>id>=0&&id!==a.id))].sort((a,b)=>a-b));
 const depths=Array(n).fill(0),visiting=new Set();function visit(i){if(depths[i])return depths[i];if(visiting.has(i))throw Error('Cyclic puzzle');visiting.add(i);let d=1;for(const j of blockers[i])d=Math.max(d,1+visit(j));visiting.delete(i);return depths[i]=d;}for(let i=0;i<n;i++)visit(i);
 const faceMetrics=Array.from({length:board.faces},(_,face)=>{const group=arrows.filter(a=>a.face===face);let turns=0;for(const a of group)for(let i=2;i<a.cells.length;i++){const x=xy(a.cells[i-2],w),y=xy(a.cells[i-1],w),z=xy(a.cells[i],w);if(y[0]-x[0]!==z[0]-y[0]||y[1]-x[1]!==z[1]-y[1])turns++;}return{count:group.length,cells:group.reduce((s,a)=>s+a.cells.length,0),free:group.filter(a=>!blockers[a.id].length).length,depth:Math.max(...group.map(a=>depths[a.id])),edges:group.reduce((s,a)=>s+blockers[a.id].length,0),turns};});
 return{blockers,faces:faceMetrics,cells:faceMetrics.reduce((s,m)=>s+m.cells,0),free:faceMetrics.reduce((s,m)=>s+m.free,0),depth:Math.max(...depths),edges:faceMetrics.reduce((s,m)=>s+m.edges,0),turns:faceMetrics.reduce((s,m)=>s+m.turns,0)};
}
export function faceDifficultyMatches(m){return m.cells>=RULES.minCells&&m.cells<=RULES.maxCells&&m.free>=RULES.minFree&&m.free<=RULES.maxFree&&m.depth>=RULES.minDepth&&m.depth<=RULES.maxDepth&&m.edges>=RULES.minEdges&&m.edges<=RULES.maxEdges&&m.turns>=RULES.minTurns&&m.turns<=RULES.maxTurns;}
export function validateBoard(board,{difficulty=true}={}){
 if(!board||board.version!==RULES.version||board.faces!==RULES.faces||board.width!==RULES.width||board.height!==RULES.height||!Array.isArray(board.arrows)||board.arrows.length!==RULES.count)throw Error('Invalid cube puzzle');const used=new Set(),w=board.width,h=board.height;
 for(const[i,a]of board.arrows.entries()){
  if(a.id!==i||!Number.isInteger(a.face)||a.face<0||a.face>=RULES.faces||!Array.isArray(a.cells)||a.cells.length<3||a.cells.length>8)throw Error('Invalid arrow');
  for(let j=0;j<a.cells.length;j++){const c=a.cells[j],key=a.face*w*h+c;if(!Number.isSafeInteger(c)||c<0||c>=w*h||used.has(key))throw Error('Overlapping arrow');used.add(key);if(j){const p=xy(a.cells[j-1],w),q=xy(c,w);if(Math.abs(p[0]-q[0])+Math.abs(p[1]-q[1])!==1)throw Error('Disconnected arrow');}}
  const forward=new Set(ray(a.cells,w,h));if(a.cells.some(c=>forward.has(c)))throw Error('Self-blocked arrow');
 }
 const metrics=analyzeBoard(board);for(let face=0;face<RULES.faces;face++)if(metrics.faces[face].count!==RULES.faceCounts[face]||difficulty&&!faceDifficultyMatches(metrics.faces[face]))throw Error('Difficulty mismatch');return{board,metrics};
}
function candidateFace(count,random){
 const w=RULES.width,h=RULES.height,integer=n=>Math.floor(random()*n),occupied=new Set(),arrows=[];
 for(let id=0;id<count;id++){
  const oldRays=arrows.map(a=>ray(a.cells,w,h)),oldFree=oldRays.map(r=>!r.some(c=>occupied.has(c))),candidates=[];
  for(let trial=0;trial<256&&candidates.length<12;trial++){
   const head=integer(w*h),[dx,dy]=D[integer(4)],[hx,hy]=xy(head,w);if(occupied.has(head))continue;
   let clear=true;for(let x=hx+dx,y=hy+dy;inside(x,y,w,h);x+=dx,y+=dy)if(occupied.has(y*w+x)){clear=false;break;}if(!clear)continue;
   let x=hx-dx,y=hy-dy;if(!inside(x,y,w,h)||occupied.has(y*w+x))continue;const reverse=[head,y*w+x],own=new Set(reverse),target=4+integer(5);
   while(reverse.length<target){const choices=D.map(([a,b])=>[x+a,y+b]).filter(([a,b])=>inside(a,b,w,h)&&!occupied.has(b*w+a)&&!own.has(b*w+a)&&!(dx&&b===hy&&(a-hx)*dx>0)&&!(dy&&a===hx&&(b-hy)*dy>0));if(!choices.length)break;[x,y]=choices[integer(choices.length)];own.add(y*w+x);reverse.push(y*w+x);}
   if(reverse.length<3)continue;const run=dx>0?w-1-hx:dx<0?hx:dy>0?h-1-hy:hy;let score=random()+Math.min(run,3)*.75-(run===0?4:0);for(let i=0;i<oldRays.length;i++)if(oldRays[i].some(c=>own.has(c)))score+=oldFree[i]?4:1;candidates.push({cells:reverse.reverse(),score});
  }
  if(!candidates.length)return null;candidates.sort((a,b)=>b.score-a.score);const cells=candidates[0].cells;arrows.push({id,face:0,cells});for(const c of cells)occupied.add(c);
 }
 const board={version:2,width:w,height:h,faces:1,arrows};return{arrows,metrics:analyzeBoard(board).faces[0]};
}
export function generateBoard(seed,{maxAttempts=512,unfiltered=false}={}){
 const random=rngFrom(seed),arrows=[];let attempts=0;
 for(let face=0;face<RULES.faces;face++){let found=false;for(let i=0;i<maxAttempts;i++){attempts++;const c=candidateFace(RULES.faceCounts[face],random);if(!c||!unfiltered&&!faceDifficultyMatches(c.metrics))continue;arrows.push(...c.arrows.map(a=>({...a,face})));found=true;break;}if(!found)throw Error('Could not prepare cube puzzle');}
 for(let i=arrows.length-1;i>0;i--){const j=Math.floor(random()*(i+1));[arrows[i],arrows[j]]=[arrows[j],arrows[i]];}arrows.forEach((a,id)=>a.id=id);const board={version:2,width:RULES.width,height:RULES.height,faces:RULES.faces,arrows};return{board,metrics:analyzeBoard(board),attempts};
}
export function movableIds(board,remaining){const{blockers}=analyzeBoard(board);return[...remaining].filter(id=>!blockers[id].some(j=>remaining.has(j)));}
export function validateRemovalOrder(board,order){validateBoard(board);if(!Array.isArray(order)||order.length!==RULES.count)throw Error('Incomplete clear');const{blockers}=analyzeBoard(board),remaining=new Set(board.arrows.map(a=>a.id));for(const id of order){if(!Number.isInteger(id)||!remaining.has(id)||blockers[id].some(j=>remaining.has(j)))throw Error('Blocked or repeated arrow');remaining.delete(id);}return remaining.size===0;}
export function validateRun(board,result){
 validateBoard(board);if(result?.version!==RULES.version||!Number.isSafeInteger(result.elapsedMs)||result.elapsedMs<(RULES.count-1)*60||result.elapsedMs>86400000||result.elapsedMs%10||!Array.isArray(result.order)||result.order.length!==RULES.count||!Array.isArray(result.mistakes)||result.mistakes.length>=RULES.lives)throw Error('Invalid result');
 const{blockers}=analyzeBoard(board),remaining=new Set(board.arrows.map(a=>a.id)),events=[...result.order.map(e=>({...e,correct:true})),...result.mistakes.map(e=>({...e,correct:false}))];
 for(const e of events)if(!Number.isSafeInteger(e.id)||e.id<0||e.id>=RULES.count||!Number.isSafeInteger(e.atMs)||e.atMs<0||e.atMs>result.elapsedMs)throw Error('Invalid move');events.sort((a,b)=>a.atMs-b.atMs);let last=-60;
 for(const e of events){if(e.atMs<last+60||!remaining.has(e.id))throw Error('Invalid move');const blocked=blockers[e.id].some(j=>remaining.has(j));if(e.correct){if(blocked)throw Error('Blocked arrow');remaining.delete(e.id);}else if(!blocked)throw Error('Invalid mistake');last=e.atMs;}
 if(remaining.size||result.elapsedMs-last>100)throw Error('Incomplete clear');return true;
}
export{formatClearTime,arrowLeaders}from'./core.js?v=20261205-arrow';
