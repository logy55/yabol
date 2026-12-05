export const RULES=Object.freeze({version:1,width:12,height:12,count:24,minCells:96,maxCells:112,minFree:7,maxFree:10,minDepth:4,maxDepth:6,minEdges:23,maxEdges:32,minTurns:28,maxTurns:42});
const D=[[0,-1],[1,0],[0,1],[-1,0]];
export function rngFrom(seed){let x=seed>>>0;return()=>{x=(Math.imul(x,1664525)+1013904223)>>>0;return x/4294967296;};}
const xy=(n,w)=>[n%w,Math.floor(n/w)],inside=(x,y,w,h)=>x>=0&&y>=0&&x<w&&y<h;
export function direction(cells,w){const a=xy(cells.at(-2),w),b=xy(cells.at(-1),w);return[b[0]-a[0],b[1]-a[1]];}
export function analyzeBoard(board){
 const {width:w,height:h,arrows}=board,owners=Array(w*h).fill(-1);for(const a of arrows)for(const c of a.cells)owners[c]=a.id;
 const blockers=arrows.map(a=>{const head=xy(a.cells.at(-1),w),[dx,dy]=direction(a.cells,w);let mask=0;for(let x=head[0]+dx,y=head[1]+dy;inside(x,y,w,h);x+=dx,y+=dy){const id=owners[y*w+x];if(id>=0&&id!==a.id)mask|=1<<id;}return mask;});
 const depth=Array(arrows.length).fill(0),visiting=new Set();function visit(i){if(depth[i])return depth[i];if(visiting.has(i))throw Error('Cyclic puzzle');visiting.add(i);let n=1;for(let j=0;j<arrows.length;j++)if(blockers[i]&(1<<j))n=Math.max(n,1+visit(j));visiting.delete(i);return depth[i]=n;}
 for(let i=0;i<arrows.length;i++)visit(i);let turns=0;for(const a of arrows)for(let i=2;i<a.cells.length;i++){const x=xy(a.cells[i-2],w),y=xy(a.cells[i-1],w),z=xy(a.cells[i],w);if(y[0]-x[0]!==z[0]-y[0]||y[1]-x[1]!==z[1]-y[1])turns++;}
 return{blockers,cells:owners.filter(x=>x>=0).length,free:blockers.filter(x=>x===0).length,depth:Math.max(...depth),edges:blockers.reduce((s,b)=>s+b.toString(2).replaceAll('0','').length,0),turns};
}
export function difficultyMatches(m){return m.cells>=RULES.minCells&&m.cells<=RULES.maxCells&&m.free>=RULES.minFree&&m.free<=RULES.maxFree&&m.depth>=RULES.minDepth&&m.depth<=RULES.maxDepth&&m.edges>=RULES.minEdges&&m.edges<=RULES.maxEdges&&m.turns>=RULES.minTurns&&m.turns<=RULES.maxTurns;}
export function validateBoard(board,{difficulty=true}={}){
 if(!board||board.version!==1||board.width!==RULES.width||board.height!==RULES.height||!Array.isArray(board.arrows)||board.arrows.length!==RULES.count)throw Error('Invalid puzzle');const used=new Set(),w=board.width,h=board.height;
 for(const[aIndex,a]of board.arrows.entries()){
  if(a.id!==aIndex||!Array.isArray(a.cells)||a.cells.length<3||a.cells.length>6)throw Error('Invalid arrow');
  for(let i=0;i<a.cells.length;i++){const c=a.cells[i];if(!Number.isSafeInteger(c)||c<0||c>=w*h||used.has(c))throw Error('Overlapping arrow');used.add(c);if(i){const p=xy(a.cells[i-1],w),q=xy(c,w);if(Math.abs(p[0]-q[0])+Math.abs(p[1]-q[1])!==1)throw Error('Disconnected arrow');}}
  const head=xy(a.cells.at(-1),w),[dx,dy]=direction(a.cells,w);for(const c of a.cells.slice(0,-1)){const p=xy(c,w);if((dx&&p[1]===head[1]&&(p[0]-head[0])*dx>0)||(dy&&p[0]===head[0]&&(p[1]-head[1])*dy>0))throw Error('Self-blocked arrow');}
 }
 const metrics=analyzeBoard(board);if(difficulty&&!difficultyMatches(metrics))throw Error('Difficulty mismatch');return{board,metrics};
}
export function generateBoard(seed,{maxAttempts=256,unfiltered=false}={}){
 const random=rngFrom(seed),integer=n=>Math.floor(random()*n),w=RULES.width,h=RULES.height;
 for(let attempt=1;attempt<=maxAttempts;attempt++){
  const occupied=new Set(),arrows=[];
  for(let id=0;id<RULES.count;id++){
   let path=null;
   for(let trial=0;trial<256;trial++){
    const head=integer(w*h),[dx,dy]=D[integer(4)],[hx,hy]=xy(head,w);if(occupied.has(head))continue;
    let clear=true;for(let x=hx+dx,y=hy+dy;inside(x,y,w,h);x+=dx,y+=dy)if(occupied.has(y*w+x)){clear=false;break;}if(!clear)continue;
    let x=hx-dx,y=hy-dy;if(!inside(x,y,w,h)||occupied.has(y*w+x))continue;const reverse=[head,y*w+x],own=new Set(reverse),target=3+integer(4);
    while(reverse.length<target){const choices=D.map(([a,b])=>[x+a,y+b]).filter(([a,b])=>inside(a,b,w,h)&&!occupied.has(b*w+a)&&!own.has(b*w+a)&&!(dx&&b===hy&&(a-hx)*dx>0)&&!(dy&&a===hx&&(b-hy)*dy>0));if(!choices.length)break;[x,y]=choices[integer(choices.length)];own.add(y*w+x);reverse.push(y*w+x);}
    if(reverse.length>=3){path=reverse.reverse();break;}
   }
   if(!path)break;arrows.push({id,cells:path});for(const c of path)occupied.add(c);
  }
  if(arrows.length!==RULES.count)continue;const board={version:1,width:w,height:h,arrows},metrics=analyzeBoard(board);if(unfiltered||difficultyMatches(metrics))return{board,metrics,attempts:attempt};
 }
 throw Error('Could not prepare puzzle');
}
export function movableIds(board,remaining){const {blockers}=analyzeBoard(board),mask=[...remaining].reduce((m,id)=>m|(1<<id),0);return[...remaining].filter(id=>(blockers[id]&mask)===0);}
export function validateRemovalOrder(board,order){validateBoard(board);if(!Array.isArray(order)||order.length!==RULES.count)throw Error('Incomplete clear');const {blockers}=analyzeBoard(board);let remaining=(1<<RULES.count)-1;for(const id of order){if(!Number.isInteger(id)||id<0||id>=RULES.count||!(remaining&(1<<id))||(blockers[id]&remaining))throw Error('Blocked or repeated arrow');remaining&=~(1<<id);}return remaining===0;}
export const formatClearTime=ms=>{const n=Math.max(0,Math.floor(ms/10)),seconds=Math.floor(n/100);return String(Math.floor(seconds/60)).padStart(2,'0')+':'+String(seconds%60).padStart(2,'0')+'.'+String(n%100).padStart(2,'0');};
export function arrowLeaders(entries){const seen=new Set();return[...(Array.isArray(entries)?entries:[])].filter(e=>typeof e?.userId==='string'&&typeof e.name==='string'&&e.name.trim()&&Number.isSafeInteger(e.elapsedMs)&&e.elapsedMs>=1&&e.elapsedMs<=86400000&&Number.isFinite(e.at)).sort((a,b)=>a.elapsedMs-b.elapsedMs||a.at-b.at||a.userId.localeCompare(b.userId)).filter(e=>{if(seen.has(e.userId))return false;seen.add(e.userId);return true;}).slice(0,30);}
