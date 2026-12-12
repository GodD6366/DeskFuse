// 《越过这条线》 120 BPM，每两秒一小节。所有运动按绝对时间采样。
const W=1920,H=1080, ink='#101321',paper='#fff4da',fire='#ff5528',blue='#2543da',gold='#ffce51'
const canvas=document.createElement('canvas'), logo=new Image()
canvas.width=W
canvas.height=H
const g=canvas.getContext('2d',{alpha:false})
const {sin,cos,PI}=Math
const clamp=x=>Math.min(1,Math.max(0,x))
const mix=(a,b,u)=>a+(b-a)*u
const ramp=(t,a,d)=>clamp((t-a)/d)
const ease=(...args)=>{let k=ramp(...args);return k*k*k*(10+k*(-15+6*k))}
const pop=(...args)=>{let k=ramp(...args)-1;return 1+k*k*(2.56*k+1.56)}
const hash=i=>{let v=sin(i*237.132+13.8)*13342.365;return v-Math.floor(v)}
const grad=(a,b,...colors)=>{
  let p=g.createLinearGradient(0,a,0,b)
  colors.forEach((c,i)=>p.addColorStop(i/(colors.length-1),c))
  return p
}
function at(x,y,s,f,r=0,alpha=1){
  if(alpha<=0||s<=0)return
  g.save();g.translate(x,y);g.scale(s,s);g.rotate(r);g.globalAlpha*=clamp(alpha);f();g.restore()
}
function rect(x,y,w,h,c,r=0){
  g.fillStyle=c
  if(!r)g.fillRect(x,y,w,h)
  else {g.beginPath();g.roundRect(x,y,w,h,r);g.fill()}
}
function clip(x,y,w,h,r,f){
  g.save();g.beginPath();g.roundRect(x,y,w,h,r);g.clip();f();g.restore()
}
function circle(x,y,r,c){
  if(r<=0)return
  g.fillStyle=c;g.beginPath();g.arc(x,y,r,0,2*PI);g.fill()
}
function path(v,c,l=0){
  g.beginPath();g.moveTo(v[0],v[1])
  for(let i=2;i<v.length;i+=2)g.lineTo(v[i],v[i+1])
  if(l){g.strokeStyle=c;g.lineWidth=l;g.stroke()}
  else{g.closePath();g.fillStyle=c;g.fill()}
}
function txt(str,x,y,size,c=ink,align='center',weight=800,space=0,font='Arial, "PingFang SC"'){
  g.font=weight+' '+size+'px '+font;g.letterSpacing=space+'px';g.textAlign=align
  g.textBaseline='middle';g.fillStyle=c;g.fillText(str,x,y)
  if(weight>=800&&/[\u4e00-\u9fa5]/.test(str)){g.strokeStyle=c;g.lineWidth=size*.022;g.strokeText(str,x,y)}
}
function small(str,x,y,size=25,c=ink,align='center'){
  txt(str,x,y,size,c,align,700,2,'Menlo, "PingFang SC"')
}
function bg(c){rect(0,0,W,H,c)}
function halo(x,y,z,c,w){
  if(z<=0)return
  g.beginPath();g.arc(x,y,z,0,PI*2);g.lineWidth=w;g.strokeStyle=c;g.stroke()
}
function rays(x,y,z,t,c,N=13){
  if(t<=0||t>=1)return
  at(x,y,z,()=>{for(let i=0;i<N;i++){
    g.rotate(2*PI/N);path([0,30+125*t,0,40+125*t+65*sin(PI*t)],c,9*(1-t))
  }})
}
function arrow(x,y,s=1,r=0,c=paper){
  at(x,y,s,()=>{
    const p=[0,0,109,78,61,85,92,144,64,158,34,98,0,134,0,0]
    path(p,ink,15);path(p,c)
  },r)
}
function brand(x,y,s,color=ink){
  at(x,y,s,()=>{g.drawImage(logo,-252,-57,112,112);txt('DeskFuse',-131,3,93,color,'left',900,-5)})
}
let texture
window.init=async src=>{
  logo.src=src;await logo.decode()
  const tile=document.createElement('canvas');tile.width=tile.height=512
  const ctx=tile.getContext('2d'), pixels=ctx.createImageData(512,512)
  for(let i=0;i<pixels.data.length;i+=4){
    pixels.data.fill(hash(i)>.5?255:0,i,i+3);pixels.data[i+3]=Math.floor(hash(i+1)*23)
  }
  ctx.putImageData(pixels,0,0);texture=g.createPattern(tile,'repeat')
}
// 海面反光、帆船、飞鸟与前后岬角分层运动。画幅原点位于左上，宽 1600。
function coast(t,night=false,drift=0){
  const sky=night?['#151247','#4843ac','#ec7494','#ffae72']:['#ff4e25','#ff7840','#ffae66','#ffd27d']
  const sea=night?['#684bc0','#29348b','#0e1939']:['#f45633','#b53852','#181637']
  const sx=955+drift*.22, sy=440+13*sin(t*.4)
  rect(0,0,1600,565,grad(0,565,...sky))
  for(let j=0;j<68;j++){
    let d=(j+1)*8
    rect(0,d,1600,1.4,'#ffeaa420')
    if(night)circle(hash(j)*1600,hash(j+51)*403,1.2+hash(j+8)*2,'#fff7c6bd')
  }
  for(let j=0;j<5;j++)circle(sx,sy,224+j*38,'#ffdf7716')
  circle(sx,sy,225,night?'#ffe9be':'#fff6ae')
  for(let i=0;i<22;i++){
    const x=(hash(i+87)*2000+6*t)%2000-300,y=110+hash(i+91)*366
    path([x,y,x+80,y-6,x+105,y-14,x+146,y-16,x+189,y-5,x+298,y],night?'#f99da357':'#fff2b54d')
  }
  rect(0,560,1600,540,grad(560,1060,...sea))
  for(let i=0;i<490;i++){
    let y=hash(i+87),x=hash(i)*1770-100+sin(i+t)*18
    let glow=Math.abs(x-sx)<180*hash(i+15)+40
    rect(x,565+y*y*510,8+hash(i+16)*(35+95*y),1+hash(i+3)*(2+y*4),glow?'#ffdc86b5':'#ffb48648')
  }
  for(let j=0;j<4;j++){
    const c=(night?['#6b4278','#41316b','#211f53','#10152f']:['#dd4641','#a32f50','#502148','#181733'])[j]
    for(const side of [-1,1]){
      const shore=564+j*78
      const tip=885+side*(32+j*137)+drift*(.4+.2*j)
      let a=[tip,shore]
      for(let k=1;k<=23;k++){
        const x=tip+side*k*52
        const y=shore-Math.pow(k/15,.72)*(190+47*j+82*sin(x*.008+j*1.25)+hash(k+j)*72)
        a.push(x,y)
      }
      a.push(tip+side*1200,shore)
      path(a,c)
    }
  }
  at(1330+drift,568,1,()=>{
    path([-32,82,-13,-34,14,-34,35,82],paper)
    path([-23,32,-18,3,20,3,25,32],fire)
    rect(-20,-55,40,28,ink);rect(-12,-50,24,14,gold)
    path([-30,-55,0,-78,30,-55],ink);rect(-28,-30,56,7,ink)
    path([-135,59,-48,37,8,42,58,32,145,50,180,140,-126,123],ink)
  })
  at(750+95*sin(.19*t)+drift*.76,733+4*sin(t*2),1,()=>{
    path([-100,0,93,-2,62,22,-75,22],ink)
    path([-9,-10,-9,-195,-98,-10],paper);path([1,-160,75,-12,1,-10],gold)
    rect(-5,-205,4,206,ink);path([-4,-204,46,-188,-4,-180],fire)
    for(let i=0;i<9;i++)rect(-70+hash(i)*75+sin(i+t*3)*10,30+10*i,110-9*i,4,'#ffdf985e')
  },.04*sin(t*2))
  for(let j=0;j<8;j++){
    at(320+(j*106+28*t)%830,238+sin(j*8)*77+sin(t+j)*14,1.15-.077*j,()=>{
      const wing=-15+sin(t*4+j)*9
      path([-29,wing,-11,wing*.76,0,-4,12,wing*.8,28,wing,10,wing/2,0,5,-12,wing/2],ink)
    },.25*sin(j))
  }
  path([0,720,108,733,255,819,362,825,500,917,673,977,1046,1024,1234,960,1460,831,1600,811,1600,1140,0,1140],ink)
}
// 统一的竖版海报原稿，尺寸 600 x 800。
function poster(t,title=1,details=true){
  clip(0,0,600,800,0,()=>{
    at(-430,130,.78,()=>coast(t,false,30*sin(t*.25)))
    rect(0,0,600,260,grad(0,260,fire,fire,'#ff552800'))
    small('SUNSET     /     CINEMA',32,44,20,ink,'left')
    small('VOL.  01',565,44,18,ink,'right')
    rect(32,68,536,2,ink)
    at(300,151,title,()=>txt('落日放映会',0,0,103,ink,'center',900,-4))
    rect(0,706,600,94,ink)
    if(details){
      txt('19:30',32,754,64,paper,'left',900,-3)
      txt('三号码头',563,754,39,paper,'right')
    }
  })
}
function key(x,y,w,h,label,press=0,face=paper){
  at(x,y+press*12,1,()=>{
    rect(-w/2-4,-h/2-4,w+8,h+24-press*12,ink,19)
    rect(-w/2,-h/2,w,h+16-press*12,face===paper?'#c4ae93':'#b73926',16)
    rect(-w/2,-h/2,w,h,face,16)
    txt(label,0,2,h*.54)
  })
}
function keyboard(u=0){
  rect(-361,-113,622,249,ink,27)
  rect(-356,-108,612,229,'#d8d1c1',22)
  for(let j=0;j<4;j++)for(let i=0;i<12;i++){
    if(j===3&&i>2&&i<9)continue
    let x=-323+49.5*i,y=-80+j*53
    const w=(j===3&&i===2)?340:44
    let hot=(i===2&&j===3)||i===11&&j===2
    const h=Math.abs(u-i-j*12)<.6
    rect(x-22,y-20,w,49,ink,7);rect(x-22,y-20+(h?6:0),w,41,h?gold:hot?fire:paper,7)
    if(!hot)txt(['1234567890−=','QWERTYUIOP[]','ASDFGHJKL;\' ','Z****    ◁▽▷'][j][i],x,y+2,18)
  }
  rect(287,-104,128,234,ink,64);rect(292,-100,118,218,paper,60)
  rect(349,-100,4,93,ink);rect(339,-57,24,53,ink,15);rect(345,-49,12,36,fire,9)
}
function display(x,y,w,t,pc=false,content=()=>{},drift=0){
  at(x,y,w/1600,()=>{
    if(pc){
      rect(-129,385,258,270,ink,12);rect(-267,618,534,42,ink,22)
      rect(-95,490,190,127,'#323343',6)
    }
    rect(-836,-486,1672,972,ink,48)
    clip(-800,-450,1600,900,25,()=>{
      at(-800,-450,1,()=>coast(t,pc,drift))
      if(pc){
        rect(-800,377,1600,73,'#f5edffdc')
        for(let i=0;i<4;i++)rect(-177+i%2*23,392+Math.floor(i/2)*23,20,20,blue)
        for(let i=0;i<5;i++)rect(-91+i*66,392,43,43,[paper,gold,fire,blue,ink][i],10)
      }else{
        rect(-800,-450,1600,52,'#fff4dacf')
        txt('Finder     文件     编辑     显示',-750,-421,26,ink,'left')
        small('18:46',731,-421,25,ink,'right')
        rect(-88,-462,176,56,ink,15)
      }
      content()
    })
    if(!pc){
      rect(-922,470,1844,78,ink,42);rect(-920,468,1840,32,'#a4a4ae',16)
      rect(-155,463,310,25,ink,11)
    }
  })
}
function split(t,open){
  const gap=60*(1-open)
  at(960,540,1,()=>{
    clip(-1000,-600,1000-gap,1200,0,()=>at(-1470,-540,1.19,()=>coast(t)))
    clip(gap,-600,1000,1200,0,()=>at(-600,-540,1.19,()=>coast(t,true)))
    if(gap>0)rect(-gap,-600,2*gap,1200,ink)
  })
}
function intro(t){
  if(t<2){
    bg(ink)
    const hit=ease(t,.1,.4)-.32*ease(t,.5,.23)+.32*ease(t,.94,.31)
    const shake=(sin(t*120)*16)*Math.max(0,1-ramp(t,.5,.25))*Number(t>.5)
    at(shake,0,1,()=>split(t,0))
    txt('Mac',450,264,219,ink,'center',900,-11)
    txt('Windows',1470,264,173,paper,'center',900,-10)
    const x=mix(90,895,hit),y=654-hit*150
    arrow(x,y,1.54,1.03)
    for(const a of [.5,1.25])rays(896,504,1.3,ramp(t,a,.42),paper)
    at(960,886,pop(t,.57,.38),()=>{
      rect(-419,-81,838,162,ink,85);txt('两台电脑。',15,6,114,paper)
    })
  }else if(t<6){
    bg(paper)
    const u=ease(t,3.43,.57)
    const z=ease(t,5.42,.58)
    at(960,540,1+z*3,()=>{
      for(let i=0;i<2;i++){
        const sign=i*2-1
        at(sign*454*(1-u),25+u*30,1+u*.29,()=>keyboard(-5),sign*(.15+.04*sin(t*4))*(1-u),i?1-u:1)
      }
      if(t<4){
        at(0,-285,pop(t,2,.4),()=>txt('两套键鼠？',0,0,185,ink,'center',900,-7))
        arrow(182+244*(1-u),252,1.05)
        arrow(-357*(1-u)+182*u,252,1.05,0,fire)
      }else{
        at(0,-272,pop(t,4,.35),()=>txt('一套就够。',20,0,186,fire,'center',900,-7))
        at(0,336,pop(t,4.26,.39),()=>brand(-15,0,1.18))
        rays(448,-56,.98,ramp(t,4,.56),fire)
      }
    })
  }else{
    const roll=ease(t,6,1.37),cross=ease(t,8.32,1.28)
    bg(paper)
    at(960,540,2.12-1.12*roll,()=>{
      display(-457,-86,775,t,false,undefined,roll*64)
      display(444,-86,800,t,true,()=>{
        at(0,-15,pop(t,10,.35),()=>{
          rect(-523,-175,1046,350,paper,26)
          small('POSTER  /  01',-461,-100,33,ink,'left')
          txt('海报设计'.slice(0,Math.floor(ramp(t,10.5,1)*4)), -470,43,136,ink,'left')
          if(t<11.6)rect(-461+136*Math.floor(ramp(t,10.5,1)*4),-28,7,134,fire)
        })
      },-roll*64)
      at(0,330,.8,()=>keyboard(t>10.5&&t<11.7?Math.floor(t*8)%11+12:-1))
      const x=mix(-590,552,cross)+58*sin(t*2),y=-68+87*cos(t*1.57)
      if(cross>0&&cross<1)for(let j=10;j>0;j--)at(x-30*j,y+j*4,1,()=>arrow(0,0,.61,.12,fire),0,.54-j*.05)
      arrow(x,y,.77,.12)
      rays(0,-70,1.33,ramp(t,8.97,.46),fire)
    })
    at(960,115,roll,()=>txt(t<9?'鼠标滑过屏幕边缘':'键盘也跟着切换',0,0,104))
    if(t>7.33){
      small('Mac',455,853,32)
      small('Windows',1499,853,32)
    }
  }
}
function copy(t){
  const move=ease(t,15.45,1.55), paste=pop(t,19,.41)
  bg(ink)
  at(960-move*1920,540,1,()=>{
    rect(-960,-540,1920,1080,fire)
    rect(960,-540,1920,1080,blue)
    at(-30,-8,1.02+.035*sin(t*1.8),()=>{
      rect(-718,-181,1460,390,ink,31);rect(-730,-198,1460,390,paper,31)
      for(let i=0;i<3;i++)circle(-665+i*43,-132,14,[fire,gold,'#319984'][i])
      small('海报文案',0,-127,29)
      rect(-730,-76,1460,3,ink)
      const sel=ease(t,13,.75)
      rect(-473,-46,946*sel,212,'#92c8ff')
      txt('落日放映会',0,70,183)
      arrow(-470+946*sel,125,.78)
    },-.034)
    txt('在 Mac 上复制',0,-365,116)
    at(0,352,pop(t,14,.3),()=>{
      let p=sin(PI*ramp(t,14.45,.25))
      key(-100,0,169,133,'⌘',p);key(100,0,169,133,'C',p)
    })
    at(1920,0,1,()=>{
      at(0,0,1,()=>{
      txt('到 Windows',-808,-261,124,paper,'left',900,-6)
      txt('直接粘贴',-810,-93,150,paper,'left',900,-5)
      at(-525,139,pop(t,17.8,.3),()=>{
        let p=sin(PI*ramp(t,18.86,.28))
        key(-104,0,234,133,'Ctrl',p);key(114,0,153,133,'V',p)
      })
      small('跨设备剪贴板',-789,336,44,paper,'left')
      },0,ease(t,17.12,.38))
      at(447,0,1.076+.036*sin(t),()=>{
        rect(-305,-407,637,842,ink)
        at(-300,-400,1,()=>poster(t,paste,false))
        if(!paste)rect(-251,-302,7,103,paper)
      },.035)
      rays(764,-314,1.1,ramp(t,19,.54),gold)
      arrow(580,-138+73*sin(t*1.8),.92)
    })
    if(t>=15&&t<19.1){
      const dock=ease(t,16.17,.95)
      const settle=ease(t,18.7,.4)
      const z=pop(t,15,.35)*(1-.47*dock)*(1-settle)
      at(-13+move*1920+dock*466,-46-149*sin(move*PI)-224*dock,z,()=>{
        rect(-414,-96,828,192,ink,100)
        txt('落日放映会',0,6,115,paper)
      },-.13+.24*move-.075*dock)
    }
  })
}
function ticket(t,light){
  rect(-448,-208,912,426,ink,23);rect(-456,-218,912,426,paper,23)
  clip(-456,-218,327,426,21,()=>{
    at(-737,-200,.51,()=>coast(t,true))
  })
  for(let i=0;i<16;i++)rect(-107,-205+i*26,3,13,ink)
  small('露天电影    /    入场券',-53,-147,27,ink,'left')
  rect(-48,-103,456,3,ink)
  txt('19:30',-59,-4,145,ink,'left',900,-6)
  rect(93,78,138*light,81,gold,6)
  txt('三号码头',-45,122,67,ink,'left')
  for(let i=0;i<23;i++)rect(260+i*6,80,2+hash(i)*3,77,ink)
}
function search(t){
  if(t<24){
    bg(ink)
    for(let i=0;i<14;i++){
      const x=(i%2?1:-1)*(625+170*cos(i*10)),y=-880+((i*243+(t-20.5)*255)%1860)
      at(960+x,540+y,.57,()=>{
        rect(-347,-225,694,450,paper,19)
        clip(-328,-206,656,412,9,()=>at(-328,-206,.42,()=>coast(t,i%3===0)))
        rect(-328,113,656,93,i%3?blue:fire)
        small('IMG_0'+(849-i)+'.PNG',-288,164,34,paper,'left')
      },sin(i*11)*.35+.19*sin(t))
    }
    at(960,540,pop(t,20.5,.34),()=>{
      rect(-605,-283,1210,566,ink,44)
      txt('几点开场？',22,-99,177,paper)
      at(0,111,pop(t,21.68,.4),()=>txt('记在截图里了。',28,0,134,gold))
    },-.04)
  }else if(t<30){
    bg(gold)
    const find=ease(t,25.92,.53),zoom=ease(t,27.77,.6)
    at(960,540,1+.12*zoom,()=>{
      txt('搜截图里的字',0,-376,123)
      at(0,-206,1,()=>{
        rect(-542,-70,1084,140,ink,80);rect(-536,-64,1072,128,paper,80)
        halo(-455,-6,24,ink,7);path([-438,12,-419,31],ink,7)
        let n=Math.floor(ramp(t,24.55,1.04)*2)
        txt(n?'码头'.slice(0,n):'搜索剪贴板',-368,4,63,n?ink:'#848182','left',700)
        if(t<26)rect(-371+n*64,-33,5,68,blue)
      })
      for(let i=-1;i<=1;i+=2){
        at(i*(339+1168*find),199,.95,()=>{
          rect(-285,-202,570,404,paper,18)
          clip(-268,-185,536,370,10,()=>at(-268,-185,.36,()=>coast(t,i===1)))
        },i*.18)
      }
      at(0,194,mix(.46,1.14,find),()=>ticket(t,ease(t,26.56,.39)),.26*(1-find))
      arrow(489-ease(t,26.75,.86)*265,180+ease(t,26.75,.86)*173,.77)
      rays(175,314,.62,ramp(t,27.56,.48),blue)
    })
  }else{
    bg(fire)
    const z=ease(t,30,.66)
    at(960,540,1.18-.13*z,()=>{
      at(-300,-400,1,()=>poster(t))
      at(-500,75,.66,()=>ticket(t,1),-.14,1-z)
    },.055-.11*z)
    at(323,511,pop(t,30.37,.42),()=>txt('19:30',0,0,182,ink,'center',900,-10))
    at(1590,511,pop(t,30.63,.42),()=>txt('三号码头',0,0,117))
  }
}
function folder(){
  path([-127,-77,-127,-105,-25,-105,3,-80,127,-80,127,93,-127,93],ink)
  rect(-116,-72,232,103,paper,9)
  path([-138,-47,139,-47,119,101,-119,101],ink)
  path([-128,-38,129,-38,110,92,-110,92],gold)
  small('01   /   ZIP',0,31,22)
}
function send(t){
  const drag=ease(t,33.52,1.48),drop=ease(t,35,.4),progress=ease(t,35.5,2.2)
  bg(paper)
  const zoom=1+.085*sin((t-32)*.63)
  at(960,531,zoom,()=>{
    display(-472,0,741,t)
    display(432,0,776,t,true,()=>{
      rect(-569,-309,1138,579,paper,37)
      brand(-273,-222,.89)
      rect(-493,-127,986,304,drag>.91?'#b4d4ff':'#dbdbff',20)
      txt(drop===1?'放映素材.zip':'拖入文件',0,-1,95)
      if(drop===1){
        rect(-385,90,770,16,'#9292b4',9);rect(-385,90,770*progress,16,blue,9)
      }
    })
    // 拖放发生在发送端，进度结束才在接收端显现。
    const x=mix(722,412,drag), y=mix(-147,-4,drag)-95*sin(PI*drag)
    at(x,y,.55*(1-drop),folder,-.13*drag)
    if(t<35.8)arrow(x+26,y+22,.63)
    if(t>=35.5){
      for(let j=0;j<7;j++){
        let u=ramp(t,35.5+j*.18,1.03)
        at(414-901*u,-30-216*sin(PI*u),.37*Math.pow(sin(PI*u),.42),()=>{
          rect(-112,-136,224,272,ink,16);rect(-103,-127,206,254,j%2?gold:paper,9)
          for(let k=0;k<4;k++)rect(-67,-62+k*37,134,11,ink,6)
        },u*1.6-.8)
      }
    }
    at(-481,-10,.83*pop(t,37.68,.39),()=>{
      folder()
      rect(-202,120,404,71,ink,33);txt('放映素材.zip',0,158,44,paper)
    })
    rays(-481,-10,1.38,ramp(t,37.75,.53),paper)
    small('Mac',-470,311,33)
    small('Windows',431,356,33)
  })
  txt(t<35.5?'放映素材，拖进去':'自动存到对方的下载文件夹',960,149,t<35.5?116:96)
  small('局域网文件传输',960,972,38,blue)
}
// 使用示意图案，画面不包含任何实机局域网地址。
function code(){
  rect(-264,-264,528,528,paper,26)
  at(-232,-232,16,()=>{
    for(let i=0;i<29;i++)for(let j=0;j<29;j++){
      if((i<8&&j<8)||(i>20&&j<8)||(i<8&&j>20))continue
      if(hash(i*29+j)>.49)rect(i,j,1.02,1.02,ink)
    }
    for(let [x,y] of [[0,0],[0,22],[22,0]]){
      rect(x,y,7,7,ink);rect(x+1,y+1,5,5,paper);rect(x+2,y+2,3,3,ink)
    }
  })
}
function phone(t,stage){
  rect(-221,-427,442,868,ink,72);rect(-215,-421,430,851,'#646472',69)
  rect(-211,-417,422,844,ink,68)
  clip(-193,-399,386,806,54,()=>{
    rect(-193,-399,386,806,paper)
    if(stage<1){
      rect(-193,-399,386,806,'#22232a')
      at(0,0,.61,code)
      const sy=146*sin(t*5)
      rect(-179,sy,358,6,fire)
      txt('扫一扫',0,296,38,paper)
    }else{
      brand(-40,-293,.5)
      txt('剪贴板',-159,-206,36,ink,'left')
      at(-159,-152,.53,()=>poster(t))
      rect(-159,298,318,65,ink,35);txt('保存相册',0,332,26,paper)
    }
    rect(-62,-376,124,34,ink,32)
  })
}
function share(t){
  if(t<42){
    bg(blue)
    at(494,539,.99,()=>at(-300,-400,1,()=>poster(t)),.05*sin(t*3))
    txt('复制海报图片',902,352,121,paper,'left')
    const u=pop(t,40.48,.39)
    at(907,571,u,()=>txt('同步到 Mac',0,0,137,gold,'left',900,-6))
    small('Windows   →   Mac',915,754,40,paper,'left')
    arrow(594,739,.85)
    rays(594,739,.86,ramp(t,40.45,.52),paper)
  }else{
    bg(ink)
    const scan=ease(t,42.45,1.39),got=ease(t,44.5,.6)
    at(531,520,.96,()=>{
      txt('手机扫码',-353,-177,146,paper,'left')
      at(-353,23,pop(t,43,.35),()=>txt('不用装 App',0,0,129,gold,'left',900,-5))
      small('连接同一局域网',-345,228,48,paper,'left')
    })
    at(1390,532,1-got,()=>{
      code()
      small('DeskFuse   /   Mac',0,335,35,paper)
    })
    at(1925-539*scan,877-340*scan,scan*(.98+.12*got),()=>phone(t,got),.24*(1-scan)+.07*got)
    rays(1386,537,3.2,ramp(t,45,.61),gold,18)
    if(t>46){
      const u=ramp(t,46.56,.63)
      halo(1360,901,15+103*u,'rgba(255,90,28,'+(1-u)+')',10)
    }
  }
}
function finale(t){
  if(t<55){
    bg(paper)
    const pull=ease(t,50.45,1.64)
    at(960,540-71*pull,1.08-.57*pull,()=>{
      clip(-1710,-500,3420,1000,30,()=>{
        clip(-1710,-500,1710,1000,0,()=>at(-1710,-520,1.09,()=>coast(t,false,42*sin(t*.4))))
        clip(0,-500,1710,1000,0,()=>at(0,-520,1.09,()=>coast(t,true,-70*sin(t*.4))))
        rect(-24,-500,48,1000,ink)
      })
      rect(-1728,-523,3456,48,ink,16);rect(-1728,475,3456,48,ink,16)
      rect(-1740,-516,54,1032,ink,21);rect(1687,-516,54,1032,ink,21)
      if(t<51.6){
        const u=1-ease(t,50.2,.54)
        at(0,-122,u,()=>{
          rect(-523,-111,1046,222,ink,14)
          txt('赶上了。',54,12,175,paper)
        },-.068)
        arrow(-422+905*ease(t,48.45,1.7),204+55*sin(t*4),1.05,.4)
      }
    })
    at(960,475,.78*pop(t,51.5,.52),()=>phone(t,1),-.063)
    at(960,906,pop(t,52,.45),()=>txt('三台设备，一张海报。',39,0,119))
  }else{
    const k=ease(t,55,.58)
    bg(paper)
    rect(0,0,(1-k)*961,1080,fire);rect(1920-961*(1-k),0,961*(1-k),1080,blue)
    at(960,460,pop(t,55.22,.62),()=>brand(-43,0,2.95))
    at(960,690,pop(t,56,.5),()=>txt('跨过屏幕，接着做。',37,0,97))
    at(960,862,ease(t,56.73,.47),()=>small('deskfuse.godd.cc',0,0,43,blue))
    if(t<56.3)arrow(1536+564*ease(t,55.72,.56),606+187*ease(t,55.72,.56),.86,.14,fire)
  }
}
window.draw=(t,png)=>{
  g.save();g.lineJoin='round'
  if(t<12)intro(t)
  else if(t<20.5)copy(t)
  else if(t<32)search(t)
  else if(t<40)send(t)
  else if(t<48)share(t)
  else finale(t)
  g.restore()
  g.globalAlpha=.64;rect(0,0,W,H,texture);g.globalAlpha=1
  return png?canvas.toDataURL():canvas.toDataURL('image/jpeg',.973)
}
