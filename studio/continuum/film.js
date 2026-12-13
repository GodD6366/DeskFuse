// DeskFuse / Continuum. All scene time and camera cues in quarter notes.
const canvas=document.querySelector('canvas'), mark=new Image()
mark.src='/icon'
let c=canvas.getContext('2d',{alpha:false}), seed=128
const {sin,cos,PI,exp,pow,abs,floor,sqrt}=Math
const ink='#191919', chalk='#f5f2ea', fire='#ff4917', white='#fffdf6'
const rand=()=>((seed=Math.imul(1664525,seed)+1013904223>>>0)/4294967296)
const clamp=x=>Math.min(1,Math.max(0,x))
const smooth=x=>clamp(x)**2*(3-2*clamp(x))
const ease=x=>1-(1-clamp(x))**4
const snap=x=>x<.5?8*clamp(x)**4:1-8*(1-clamp(x))**4
const pop=x=>1-exp(-6*clamp(x))*cos(8*clamp(x))
const mix=(x,y,t)=>x+(y-x)*t
function layer(x,y,s,r,draw){
  c.save();c.translate(x,y);c.rotate(r);c.scale(s,s);draw();c.restore()
}
function asset(w,h,draw){
  const a=document.createElement('canvas'), old=c
  a.width=w;a.height=h;c=a.getContext('2d');draw();c=old;return a
}
function grad(x,y,u,v,...colors){
  const g=c.createLinearGradient(x,y,u,v)
  colors.forEach((col,i)=>g.addColorStop(i/(colors.length-1),col))
  return g
}
function box(x,y,w,h,r,color,stroke,width=1){
  c.beginPath();c.roundRect(x,y,w,h,r)
  if(color){c.fillStyle=color;c.fill()}
  if(stroke){c.strokeStyle=stroke;c.lineWidth=width;c.stroke()}
}
function dot(x,y,r,color){
  c.fillStyle=color;c.beginPath();c.arc(x,y,r,0,2*PI);c.fill()
}
function line(x,y,u,v,col,w=2){
  c.beginPath();c.moveTo(x,y);c.lineTo(u,v);c.lineWidth=w;c.strokeStyle=col;c.stroke()
}
function text(str,x,y,size,color,weight=700,spacing=0,align='center',font='Helvetica Neue'){
  c.textAlign=align;c.textBaseline='middle'
  c.font=weight+' '+size+'px "'+font+'", "PingFang SC", sans-serif'
  c.letterSpacing=spacing+'px';c.fillStyle=color;c.fillText(str,x,y);c.letterSpacing='0px'
}
function mono(str,x,y,col=ink,size=29){text(str,x,y,size,col,600,2,'center','Menlo')}
function bg(color){c.fillStyle=color;c.fillRect(0,0,1920,1080)}
function shade(blur,y,opacity=.32){
  c.shadowColor='rgba(0,0,0,'+opacity+')';c.shadowBlur=blur;c.shadowOffsetY=y
}
function flat(){c.shadowColor='transparent';c.shadowBlur=0;c.shadowOffsetY=0}
const grain=asset(1920,1080,()=>{
  const a=c.createImageData(1920,1080)
  for(let i=0;i<a.data.length;i+=4){
    a.data[i]=a.data[i+1]=a.data[i+2]=rand()>.5?255:0;a.data[i+3]=rand()*16
  }
  c.putImageData(a,0,0)
})
function cursor(x,y,s=1,r=0,color=ink,edge=white){
  layer(x,y,s,r,()=>{
    const p=new Path2D('M0 0 L9 109 Q10 115 15 111 L38 87 L61 136 Q63 140 67 138 L85 129 Q88 127 86 123 L62 75 L99 74 Q105 73 101 68 Z')
    c.lineJoin='round';shade(14,7,.25);c.lineWidth=10;c.strokeStyle=edge;c.stroke(p);flat()
    c.fillStyle=color;c.fill(p)
  })
}
function burst(t,x,y,col,r=190){
  if(t<0||t>1)return
  layer(x,y,1,0,()=>{
    for(let i=0;i<12;i++){
      c.rotate(PI/6)
      line(0,r*ease(t*.87),0,r*(.2+.8*ease(t)),col,9*(1-t))
    }
  })
}
const caps=new Map()
function cap(x,y,w,h,d,id,label='',fs=110){
  const key=[w,h,id,label].join(':')
  if(!caps.has(key)){
    const [hi,lo,edge,wall,base]=[
      ['#414246','#191a1d','#737378','#2d2e32','#0a0a0c'],
      ['#fffef8','#dbd9d2','#ffffff','#c3c0b7','#797874'],
      ['#ff773e','#f23504','#ffb793','#e93b0a','#942404']
    ][id]
    const r=Math.min(w,h)*.156
    caps.set(key,asset((w+120)*2,(h+150)*2,()=>{
      c.scale(2,2);c.translate(60,60)
      shade(27,19,.53)
      box(0,28,w,h,r,base);flat()
      box(0,4,w,h+23,r,grad(0,0,w,0,base,wall,wall,base))
      box(0,0,w,h,r,grad(0,0,0,h,edge,wall))
      box(2,3,w-4,h-6,r-2,grad(0,0,w*.45,h,hi,lo))
      if(label)text(label,w/2,h/2,fs,id===1?ink:white,600,-fs*.04)
    }))
  }
  c.drawImage(caps.get(key),x-w/2-60,y-h/2-60-d,w+120,h+150)
}
function bank(b,end=false){
  bg('#0d0d0f')
  const t=end?b-48:b, reveal=snap((t-2)/2)
  const zoom=end?1.75-.9*smooth(t/5):2.4-1.46*reveal+16*snap((t-6)/2)
  const angle=end?.48-.48*smooth(t/6):-.38+.38*smooth(t/6)
  layer(960,540,zoom,angle,()=>{
    c.scale(1,.72+.28*smooth(t/6))
    for(let j=-8;j<=8;j++)for(let i=-11;i<=11;i++){
      const x=i*158,y=j*112, dist=Math.hypot(i,j*.8)
      if(abs(x)*zoom>1450||abs(y)*zoom>1700)continue
      const phase=t-dist*.29
      const wave=phase<0?0:pow(.5+.5*cos(PI*phase),4)
      const hit=exp(-10*(t%1))
      let id=0,d=wave*42
      if(end){
        id=wave>.62?2:wave>.05?1:0
        if(t>4+dist*.18)id=0
        if(i===0&&j===0)id=2
      }else{
        if(i===0&&j===0){id=2;d=(28-26*hit)*(1-smooth(t-6))}
        else if(t>=4&&abs(i)<=1&&abs(j)<=1)id=1
        else if(phase>0&&wave>.64)id=phase>2?2:1
      }
      if(end){
        const drop=snap((t-4-dist*.115)/.98)
        if(drop<1)layer(x,y+drop*310,1-drop,drop*.8,()=>cap(0,0,150,104,d,id))
      }else cap(x,y,150,104,d,id)
    }
  })
  if(end&&t>=4){
    const a=snap((t-4)/1.66), shrink=snap((t-6.25)/1.75)
    c.globalAlpha=a;bg(chalk);c.globalAlpha=1
    layer(960,540,1.06-.447*shrink,-.29*(1-a),()=>{
      const plate=snap((t-5.6)/1.04)
      if(plate>0) {
        shade(51,19,.2)
        box(-265*plate,-265*plate,530*plate,530*plate,96*plate,grad(0,-265,0,265,'#313237','#1d1e21'))
        flat()
      }
      const fade=smooth((t-6.65)/.85)
      c.globalAlpha=1-smooth((t-7.45)/.2)
      for(const [idx,x,y,w,h] of [[0,-114,-51,218,138],[1,113,-30,218,138],[2,-89,81,172,110]]){
        const fly=snap((t-4-.4*idx)/1.55)
        if(fly>0)layer(x*(1+5*(1-fly)),y*(1+7*(1-fly)),fly,(idx-1.3)*(1-fly),()=>cap(0,0,w,h,0,idx?1:2))
      }
      c.globalAlpha=fade
      c.drawImage(mark,-333,-333,666,666);c.globalAlpha=1
    })
  }
  if(!end){
    const k=snap((t-1.8)/2.2)
    cursor(974+450*(1-k)+1400*snap((t-4.3)/1.7),534+244*(1-k),1.37-.5*k,-.14)
    burst(t-4,960,540,white)
  }
}
// Painted in depth planes. Reuse the same artwork on the clipboard and the shelf.
function ridge(x,k){
  return 393+63*k+sin(x*.004+k*2.3)*101+cos(x*.011-k)*28+sin(x*.027+k*7)*13+cos(x*.067)*3
}
const peaks=['#efa17b','#e05a32','#a13928','#512930','#221e25'].map((col,k)=>asset(2500,1080,()=>{
  c.translate(300,0)
  c.fillStyle=grad(0,340,0,800,col,k<3?'#ffc393':col)
  c.beginPath();c.moveTo(-300,1080)
  for(let i=-300;i<2200;i++)c.lineTo(i,ridge(i,k)+rand()*6)
  c.lineTo(2200,1080);c.fill()
  for(let i=0;i<5300;i++){
    const x=rand()*2500-300,y=ridge(x,k)
    line(x,y+4,x-rand()*100,y+rand()*120,'#3000190b',rand()*3)
    if(k>=3){
      const h=rand()**3*(k===4?46:20)
      line(x,y+8,x,y-h,col,1.6)
      for(let j=1;j<7;j++)line(x-h*j*.02,y-h+h*j/6,x+h*j*.02,y-h+h*j/6,col,2)
    }
  }
}))
const lake=asset(1920,320,()=>{
  box(0,0,1920,320,0,grad(0,0,0,320,'#ffb77b','#fb6834','#702e2b'))
  for(let i=0;i<6500;i++){
    const x=rand()*1920,y=rand()*320
    box(x,y,rand()*(20+y*.28),rand()*4,1,abs(x-1120)<rand()*220?'#fff1b4ac':'#23172348')
  }
})
function landscape(t){
  bg(grad(0,0,0,800,'#f1c396','#f9e5bc','#ffbf87'))
  dot(1110,393-65*sin(t),254,'#ff3b0a')
  for(let k=0;k<5;k++)c.drawImage(peaks[k],-300+sin(t)*(k+1)*47,0)
  c.drawImage(lake,0,760)
  for(let i=0;i<32;i++){
    const y=764+i*10
    line(1090+sin(i*46+t*4)*130,y,1120+cos(t*4+i)*110,y,'#ffefbb80',3)
  }
  for(let i=0;i<9;i++){
    const x=480+i*63+t*64,y=245+sin(i*32)*57-i*8
    const h=sin(t*8+i)*12
    c.beginPath();c.moveTo(x-18,y-h);c.quadraticCurveTo(x-4,y-6,x,y+3)
    c.quadraticCurveTo(x+4,y-6,x+18,y-h);c.strokeStyle=ink;c.lineWidth=3;c.stroke()
  }
}
function title(b){
  bg(fire)
  const t=b-8
  for(let i=0;i<4;i++){
    const k=ease((t-i*.17)*1.4)
    layer(378+i*386,526+(1-k)*860,1+.18*(1-k),.18*(1-k),()=>{
      text('两台电脑'[i],0,0,380,ink,900,-10)
    })
  }
  const a=snap(t-1.25)
  line(233,804,233+1454*a,804,ink,8)
  if(t>=2){
    mono('macOS',300,866);mono('Windows',1600,866)
    cursor(232+1450*smooth((t-2)/1.48),805,1.2,-.12,white,ink)
    burst(t-2,230,800,white)
  }
  const s=snap(t-3)
  if(s>0)box(0,1080*(1-s),1920,1080,0,chalk)
}
function monitor(x,y,s,side,t,inside){
  layer(x,y,s,0,()=>{
    const metal=grad(-123,0,123,0,'#a6a4a0','#f6f5f1','#c3c2bc','#8f8d88')
    shade(27,17,.23);box(-167,306,334,14,7,'#9d9a92');flat()
    box(-85,185,170,126,7,grad(0,216,0,310,'#767570','#aaa9a5','#e6e4dd'))
    box(-166,304,332,9,5,metal)
    box(-412,-242,824,484,24,metal)
    box(-409,-239,818,478,22,'#141416')
    box(-393,-223,786,446,9,ink);c.clip()
    if(inside)return inside()
    const light=side===1
    box(-400,-230,800,460,0,light?'#ffa784':'#101115')
    for(let i=0;i<42;i++){
      const p=i/42,a=i*13-240+sin(t*.83+p*4+side)*44
      c.beginPath();c.moveTo(-430,a)
      c.bezierCurveTo(-30,a+310*cos(t*.61+p),10,a-380*sin(t*.42+p*3),450,a-262)
      c.lineTo(450,350);c.lineTo(-430,350);c.closePath()
      c.fillStyle=light?'hsl('+(12+p*10)+' 100% '+(42+p*38)+'%)':'hsl(225 8% '+(8+p*31)+'%)'
      c.fill();c.strokeStyle=light?'#ffebbb80':'#ffffff55';c.lineWidth=2;c.stroke()
    }
  })
}
function cross(b){
  const t=b-12, p=smooth((t-2)/4)
  bg(chalk)
  const z=1+.8*(1-ease(t))+.066*sin(p*PI)+2*snap(t-7)
  layer(960,540,z,0,()=>{
    c.translate(-960,-540)
    text('一套键鼠',960,167-290*(1-ease(t*1.6)),132,ink,850,-6)
    for(let i=0;i<2;i++){
      const x=520+i*880,y=585+(1-ease(t-i*.22))*850
      monitor(x,y,1,i,t)
      mono(i?'Windows':'macOS',x,y+385)
    }
    for(let i=10;i>=0;i--){
      const v=smooth((t-2-i*.046)/4)
      if(i&&abs(p-v)<.004)continue
      c.globalAlpha=i?.48-i*.036:1
      cursor(420+1080*v,537-88*sin(v*PI*2),1.14+.38*sin(v*PI),-.18+.28*v,i?fire:white,i?fire:ink)
    }
    c.globalAlpha=1
    burst(t-4,960,537,fire,260)
    burst(t-6,1500,537,white)
  })
}
function print(t,w=800){
  layer(0,0,w/1920,0,()=>{
    shade(48,35,.29);box(-996,-576,1992,1152,8,white);flat()
    c.translate(-960,-540);box(0,0,1920,1080,0,ink);c.clip();landscape(t)
  })
}
function copy(b){
  const v=b>=24,t=(b-20)%4, move=snap((t-2.9)/1.1)
  bg(v?ink:chalk)
  const col=v?chalk:ink
  const x=v?1370:550, y=531
  const zoom=v?1+1.58*move:1
  layer(mix(x,960,v?move:0),y+9*move,zoom,0,()=>{
    if(v&&t<2){
      box(-415,-245,830,490,20,null,'#ffffff40',3)
      line(-40,0,40,0,chalk,5);line(0,-40,0,40,chalk,5)
    }else{
      const s=v?pop((t-2)*1.54):ease(t*1.65)
      if(s>0)layer(0,0,s,(v?.085:-.085)*(1-move),()=>{
        print((b-20)*.18,862)
        if(!v&&t>=2)box(-468,-280,936,560,6,null,fire,6)
      })
    }
  })
  if(v&&move>.91)return
  layer(v?490-1100*move:1420+1200*move,540,1,0,()=>{
    text(v?'那边粘贴':'这边复制',0,-187,121,col,800,-5)
    mono(v?'Windows':'macOS',0,-63,col,27)
    for(let i=0;i<2;i++){
      const d=t-1-i
      const press=d>=0?exp(-d*6)*24:0
      cap(i?156:-128,154+press+510*(1-ease(t*1.5-i*.19)),i?210:316,203,0,i?2:1,
        i?(v?'V':'C'):(v?'Ctrl':'⌘'),i?118:v?91:119)
    }
    burst(t-2,160,145,fire,238)
  })
}
function vista(b){
  const t=b-28, h=snap((t-2.7)/1.3)
  bg(chalk)
  layer(960,540,1.16-.135*smooth(t/3)-.735*h,-.02*sin(t),()=>{
    print(1.44+t*.4,1920)
  })
}
function shelf(b){
  const t=b-32, swap=snap((t-3.4)/1.2), k=snap((t-1)/1), u=snap((t-5)/1)
  bg(grad(0,0,1920,1080,chalk,'#ddd9d0'))
  const x=960+sin(swap*2*PI)*141
  const y=540+152*k-195*u
  const l=1-.48*k+.59*u
  for(let i=0;i<2;i++){
    const offset=1920*(i-swap)
    text(i?'另一台取出':'这台放入',960+offset,145,112,ink,800,-5)
    mono(i?'MAC   /   B':'MAC   /   A',960+offset,249)
  }
  const tray=873+(1-ease(t))*400+430*snap(t-6.9)
  layer(960,tray,1,0,()=>{
    shade(54,34,.26)
    box(-512,-189,1024,260,70,grad(0,-190,0,70,'#484748','#19191a'),'#777',3);flat()
    for(let i of [-1,1]){
      layer(i*316,-112,1,i*.09,()=>{
        box(-117,-119,234,254,22,i<0?'#f3eee3':fire)
        if(i<0){
          for(let j=0;j<6;j++)box(-83,-78+j*25,j===0?85:165,9,4,j===0?fire:ink)
        }else{
          for(let j=-6;j<=6;j++){
            const h=29+abs(74*cos(j*7.2+t*3))
            box(j*14-4,-34-h/2,8,h,4,chalk)
          }
        }
      })
    }
  })
  layer(x,y,l,.12*sin(PI*(k+u)),()=>print(3.04+t*.15,557))
  layer(960,tray,1,0,()=>{
    box(-541,-143,1082,255,61,grad(0,-144,0,112,'#ffffffb0','#eeede5e3','#c6c5c1fa'),white,4)
    box(-498,-121,996,3,1,'#ffffffcb')
    text('共享暂存抽屉',0,-14,51,ink,700,1)
    box(-56,51,112,9,5,'#00000033')
  })
  cursor(x+190*l+172*sin(PI*swap),y+22+91*sin(PI*swap),.82,-.17)
  burst(t-2,960,709,fire)
  burst(t-6,960,451,fire,376)
  const m=snap(t-7)
  if(m)dot(960,465,1190*m,ink)
}
function mesh(b){
  const t=b-40
  bg('#141416')
  const pts=[]
  layer(960,540,1+.028*sin(t*PI)+2.8*snap((t-7)/1),-.32+t*.069,()=>{
    for(let i=0;i<180;i++){
      const a=i*2.4,r=200+sqrt(i)*81
      dot(cos(a)*r,sin(a)*r,1.9,'#898786')
    }
    for(let i=0;i<7;i++){
      const a=i*PI*2/7+t*.17
      const r=332+31*cos(t*1.1+i*3)
      pts.push([cos(a)*r*1.85,sin(a)*r])
    }
    for(let i=0;i<7;i++)for(let j=0;j<i;j++){
      const [x,y]=pts[i], [u,v]=pts[j]
      const k=ease(t*1.6-i*.33)
      const f=(t*.63+i*.13+j*.45)%1
      line(x,y,mix(x,u,k),mix(y,v,k),abs(i-j)===1?'#ff5b28':'#ffaf8970',2.5)
      if(k===1)dot(mix(x,u,f),mix(y,v,f),5,white)
    }
    pts.forEach(([x,y],i)=>{
      const s=pop(t*1.6-i*.33)
      if(s<=0)return
      layer(x,y,s,.32-t*.069,()=>{
        cap(0,0,154,104,0,i%3===0?2:1)
        box(-51,-31,102,60,6,null,ink,5)
        line(-24,39,24,39,ink,5)
      })
    })
  })
  const k=ease((t-2)/.72)*(1-snap((t-6)/1.2))
  if(k)layer(960,540,k,0,()=>{
    box(-353,-116,706,232,50,fire)
    text('配对，连成网',0,-5,91,ink,850,-5)
  })
}
function logo(b){
  const t=b-56
  bg(chalk)
  const k=snap((t-.51)/1.12)
  const size=408+16*sin(PI*clamp(t*2))-111*k
  layer(960-475*k,540-36*k,1,0,()=>{
    c.drawImage(mark,-size/2,-size/2,size,size)
  })
  c.save()
  box(672,300,912*snap((t-1.26)/.86),360,0);c.clip()
  text('DeskFuse',1078,509,199,ink,800,-10);c.restore()
  c.globalAlpha=ease((t-1.65)*1.45)
  text('多台电脑，一张桌面。',970,727-39*c.globalAlpha,53,ink,600,5)
  c.globalAlpha=1
}
function frame(b){
  c.save()
  if(b<8)bank(b)
  else if(b<12)title(b)
  else if(b<20)cross(b)
  else if(b<28)copy(b)
  else if(b<32)vista(b)
  else if(b<40)shelf(b)
  else if(b<48)mesh(b)
  else if(b<56)bank(b,true)
  else logo(b)
  c.restore()
  c.save()
  if(floor(b*30)%2)c.translate(1920,0),c.scale(-1,1)
  c.globalAlpha=.57;c.drawImage(grain,0,0)
  c.restore()
}
