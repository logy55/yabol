import{cells,HIDDEN}from'./core.js?v=tetris-v1';

// Original vector badges. Kept as images so the outlined lettering scales together.
const badge=(title,kind)=>{
 const mini=kind==='mini',tones={single:['#d5fff0','#6ac3a5'],double:['#fff0c7','#eca258'],triple:['#e9ddff','#ab87e2'],tetris:['#fff2af','#eca943'],mini:['#f1ddff','#be8ce2'],full:['#d4f4ff','#74bfed']},[top,bottom]=tones[kind]||tones.full,size=mini?65:76,lineCount={single:1,double:2,triple:3}[kind];
 const svg=`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 148"><defs><linearGradient id="ink" x2="0" y2="1"><stop stop-color="${top}"/><stop offset="1" stop-color="${bottom}"/></linearGradient></defs><path d="M27 64 435 37 414 116 8 132Z" fill="#102944" stroke="#a9cce0" stroke-width="3"/><path d="m17 136 392-24-10 10-377 23Z" fill="${bottom}" opacity=".8"/><path d="m46 31 21 7-13 14-21-7Zm363 87 14 4-9 13-14-4Z" fill="${bottom}"/><path d="m445 19 5 13 14 4-13 6-4 14-6-13-14-4 13-6ZM24 77l3 9 10 3-9 4-3 10-4-9-10-3 9-4Z" fill="#fff4cb"/><g transform="rotate(-4 240 82)" font-family="Arial Black,Impact,system-ui,sans-serif" font-size="${size}" font-weight="900" font-style="italic" text-anchor="middle" stroke-linejoin="round"><text x="236" y="100" textLength="${mini?401:365}" lengthAdjust="spacingAndGlyphs" stroke="#071a31" stroke-width="13" fill="#071a31">${title}</text><text x="236" y="96" textLength="${mini?401:365}" lengthAdjust="spacingAndGlyphs" stroke="#f6fbff" stroke-width="6" fill="url(#ink)">${title}</text><text x="236" y="96" textLength="${mini?401:365}" lengthAdjust="spacingAndGlyphs" stroke="#294b6b" stroke-width="1.1" fill="url(#ink)">${title}</text></g>${lineCount?`<text x="233" y="123" font-family="Arial Black,system-ui,sans-serif" font-size="19" font-weight="900" text-anchor="middle" letter-spacing="3" fill="#f4fbff">${lineCount} ${lineCount===1?'LINE':'LINES'}</text>`:''}</svg>`;
 return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);
};
export const CLEAR_BADGES={single:badge('SINGLE','single'),double:badge('DOUBLE','double'),triple:badge('TRIPLE','triple'),full:badge('T-SPIN','full'),mini:badge('MINI T-SPIN','mini'),tetris:badge('TETRIS','tetris')};

// A separate, capped overlay avoids repainting the entire board for each spark.
export function createDropEffects(canvas,{reduced=false}={}){
 let effect=null,ctx=null,w=0,h=0,dirty=false;
 function clear(){if(dirty&&ctx)ctx.clearRect(0,0,w,h);effect=null;dirty=false;}
 function burst(from,to,now=performance.now()){
  if(reduced||to.y<=from.y)return;
  const bounds=canvas.getBoundingClientRect(),dpr=Math.min(2,devicePixelRatio||1);w=bounds.width;h=bounds.height;if(!w||!h)return;
  canvas.width=Math.round(w*dpr);canvas.height=Math.round(h*dpr);ctx=canvas.getContext('2d');ctx.setTransform(dpr,0,0,dpr,0,0);
  const end=cells(to),left=Math.min(...end.map(p=>p[0]))+.13,right=Math.max(...end.map(p=>p[0]))+.87,top=Math.min(...end.map(p=>p[1]))-HIDDEN+.2,travel=to.y-from.y;
  // Cosmetic randomness is independent of the seeded gameplay generator.
  effect={at:now,streaks:Array.from({length:8},(_,i)=>({x:left+Math.random()*(right-left),y:top+Math.random()*.4,rise:Math.min(7.5,travel*.7)*( .65+Math.random()*.35),drift:(Math.random()-.5)*.25,delay:i*9,life:360+Math.random()*120,star:i%2===0,length:1.3+Math.random()*2.4})),dust:Array.from({length:10},()=>({x:left+Math.random()*(right-left),y:top+Math.random()*.5,vx:(Math.random()-.5)*1.8,vy:-1.8-Math.random()*3.4,size:.018+Math.random()*.025}))};dirty=true;
 }
 function paint(now=performance.now()){
  if(!effect)return false;const age=now-effect.at;if(age>=550){clear();return false;}ctx.clearRect(0,0,w,h);const unit=w/10,t=age/1000;ctx.save();ctx.globalCompositeOperation='lighter';
  for(const p of effect.streaks){const a=age-p.delay;if(a<0||a>p.life)continue;const q=a/p.life,ease=1-Math.pow(1-q,1.65),x=(p.x+p.drift*ease)*unit,y=(p.y-p.rise*ease)*unit,tail=Math.min(p.y*unit-y,p.length*unit)*(1-q*.35),alpha=Math.min(1,q*8)*Math.pow(1-q,.65),gradient=ctx.createLinearGradient(x,y,x,y+Math.max(1,tail));gradient.addColorStop(0,'#ffffffff');gradient.addColorStop(.25,'#e2f3ffbb');gradient.addColorStop(1,'#c5e7ff00');ctx.globalAlpha=alpha;ctx.strokeStyle=gradient;ctx.lineWidth=Math.max(1,unit*.045);ctx.beginPath();ctx.moveTo(x,y);ctx.lineTo(x,y+tail);ctx.stroke();if(p.star){const r=unit*.24*(.65+Math.sin(q*Math.PI)*.45);ctx.fillStyle='#f9fdff';ctx.beginPath();ctx.moveTo(x,y-r);ctx.quadraticCurveTo(x+r*.14,y-r*.14,x+r*.65,y);ctx.quadraticCurveTo(x+r*.14,y+r*.14,x,y+r);ctx.quadraticCurveTo(x-r*.14,y+r*.14,x-r*.65,y);ctx.quadraticCurveTo(x-r*.14,y-r*.14,x,y-r);ctx.fill();}}
  for(const p of effect.dust){const q=Math.min(1,age/400);ctx.globalAlpha=(1-q)*.65;ctx.fillStyle='#d6efff';ctx.beginPath();ctx.arc((p.x+p.vx*t)*unit,(p.y+p.vy*t)*unit,Math.max(.6,p.size*unit),0,Math.PI*2);ctx.fill();}ctx.restore();return true;
 }
 return{burst,paint,clear};
}
