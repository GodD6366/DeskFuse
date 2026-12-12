// 《多台电脑，一起用》复用 film.js 的画布、图标和绘图原语。每小节 2 秒。
{
const white='#f8f9ff', dark='#0b0e16', orange='#ff8458', ice='#95baff', lime='#bfff95'
const muted='#505769', link='deskfuse.godd.cc'
function glow(x,y,r,color){
  const p=g.createRadialGradient(x,y,0,x,y,r)
  p.addColorStop(0,color);p.addColorStop(1,color.slice(0,7)+'00')
  rect(x-r,y-r,2*r,2*r,p)
}
function backdrop(t){
  bg(dark)
  glow(260+120*cos(t*.59),630,843,'#be462631')
  glow(1600+140*sin(t*.51),690,880,'#3757d14d')
  for(let i=0;i<42;i++) for(let j=0;j<24;j++)rect(i*48+(t*4)%48,j*48,2,2,'#ffffff17')
}
function caption(s,sub,u){
  at(960,130+28*(1-ease(u,0,.4)),1,()=>{
    txt(s,0,0,s.length>13?83:99,white,'center',900,-3)
    if(sub) txt(sub,0,108,46,'#c6c9d6','center',600)
  },0,.28+.72*ease(u,0,.3))
}
function label(x,y,s,c){
  at(x,y,1,()=>{
    txt(s,0,0,49,c,'center',700,-1)
  })
}
function shade(x,y,w,h,r,f){
  g.save();g.shadowColor='#00000055';g.shadowOffsetY=17;g.shadowBlur=42
  rect(x,y,w,h,f,r);g.restore()
}
function point(x,y,size=1,tap=-1){
  if(tap>=0&&tap<.48)halo(x,y,16+tap*180,'rgba(255,255,255,'+(1-tap/.48)+')',7)
  at(x,y,size*(1-.15*sin(PI*ramp(tap,0,.22))),()=>arrow(0,0,.87,-.12,white))
}
function wallpaper(t,pc){
  const palette=pc?['#172589','#4a6cff','#c2dfff','#5257e0','#151f66']:['#76245a','#ff6946','#ffdb90','#ff4b25','#871447']
  rect(-500,-300,1000,600,grad(-295,306,...palette))
  for(let i=0;i<5;i++){
    const k=1.25*t+i*.89, y=-258+i*119
    const p=grad(y-124,y+180,palette[(i+1)%5],palette[(i+2)%5],palette[(i+3)%5])
    g.beginPath();g.moveTo(-540,y+103*sin(k*.7))
    g.bezierCurveTo(-230,y+270*cos(k*.32),120,y-386+88*sin(k*.43),540,y+105*cos(k*.7))
    g.lineTo(540,340);g.lineTo(-540,340);g.closePath()
    g.fillStyle=p;g.fill();g.strokeStyle='#ffffff5c';g.lineWidth=2;g.stroke()
  }
}
function displayAt(x,y,z,t,pc,paint){
  at(x,y,z,()=>{
    const steel=grad(268,407,'#adb1bc','#575965','#d1d4da','#75717b')
    if(pc){
      path([-92,249,92,249,117,384,-117,384],steel)
      rect(-194,380,388,17,'#c6c8d2',7)
    }
    rect(-518,-299,1036,598,'#9396a0',31)
    rect(-515,-296,1030,592,'#070810',29)
    clip(-500,-281,1000,562,17,()=>{
      wallpaper(t,pc)
      if(pc){
        rect(-500,235,1000,46,'#eaeaffec')
        for(let j=0;j<4;j++)rect(-130+j%2*16,244+Math.floor(j/2)*16,14,14,blue)
        rect(-80,243,134,31,white,21)
        for(let j=0;j<3;j++)rect(70+j*41,244,29,28,[gold,blue,fire][j],6)
      }else{
        rect(-500,-281,1000,35,'#fff4e6e0')
        txt('Finder　文件　编辑　显示',-466,-261,18,ink,'left')
        rect(-56,-281,112,29,'#080811',9)
        small('Wi-Fi',457,-261,16,ink,'right')
      }
      paint()
    })
    if(!pc){
      rect(-562,285,1124,26,steel,11)
      rect(-86,283,172,13,'#777b86',8)
    }
  })
}
function sheet(w,h,title,pc=false){
  const x=-w/2,y=-h/2
  shade(x,y,w,h,23,white)
  rect(x,y+72,w,2,'#d7dbe6')
  if(pc){
    txt(title,x+29,y+38,30,ink,'left')
    txt('−　□　×',-x-29,y+38,27,muted,'right',500)
  }else{
    for(let i=0;i<3;i++)circle(x+35+i*29,y+37,10,[fire,gold,'#48be84'][i])
    txt(title,0,y+38,31)
  }
}
function lines(x,y,w){
  for(let i=0;i<3;i++)rect(x,y+i*36,w*[1,.84,.52][i],15,'#dbe0ed',8)
}
function picture(t){
  clip(-120,-81,240,162,10,()=>{
    rect(-120,-81,240,162,grad(-81,70,'#303499','#8fc7ff','#ffe79e'))
    circle(49,-20,34,'#ffe898')
    path([-120,74,-30,-23,18,29,68,7,120,33,120,84,-120,84],'#3958d3')
    path([-120,11,-82,4,7,62,68,30,120,52,120,85,-120,85],'#172569')
    for(let i=0;i<14;i++)circle(hash(i)*240-120,hash(i+3)*71-80,1.4+.4*sin(t*2+i),white)
  })
}
function cap(x,y,w,s,down){
  at(x,y+14*down,1,()=>{
    rect(-w/2,-78,w,177-14*down,'#85889a',25)
    rect(-w/2,-80,w,160,grad(-80,80,'#fff','#dce0ed'),25)
    txt(s,0,6,s==='Ctrl'?72:91,ink,'center',800,-2)
  })
}
function shortcut(x,y,z,pc,t){
  at(x,y,z,()=>{
    const d=sin(PI*ramp(t,-.12,.24))
    cap(-101,0,pc?230:190,pc?'Ctrl':'⌘',d)
    cap(pc?135:115,0,174,pc?'V':'C',d)
  })
}
function passage(t,a,x1,x2,y,c=white){
  const k=ease(t,a,.94)
  if(k===0||k===1)return
  for(let j=0;j<13;j++){
    const q=ease(t-j*.019,a,.71)
    circle(mix(x1,x2,q),y-65*sin(q*PI),12-j*.76,c)
  }
}
function opening(t){
  if(t<4){
    const u=ease(t,1.2,.8)
    at(960,540,1.39-.39*u,()=>{
      at(-463*u,0,1,()=>{
        txt('Mac',0,-282,90,orange)
        shortcut(0,-32,1.42,false,t-.5)
        txt('复制',0,242,133,white)
      })
      at(451,0,pop(t,1.55,.56),()=>{
        txt('Windows',0,-282,90,ice)
        shortcut(0,-32,1.42,true,t-2.4)
        txt('粘贴',0,242,133,white)
      })
      at(0,-26,pop(t,1.92,.34),()=>{
        path([-104,0,102,0,36,-63,102,0,36,63],lime,17)
      })
      passage(t,2.74,-394,381,140,lime)
    })
  }else{
    at(960,479,pop(t,4,.47),()=>brand(-32,0,2.68,white))
    at(960,702,ease(t,4.38,.49),()=>txt('一套键鼠，多台电脑',0,0,94,white))
  }
}
function input(t){
  const k=ease(t,6,.98), cross=ease(t,8.15,1.36), close=ease(t,9.72,.8)
  caption(t<9?'配对后，按桌面位置排列屏幕':'鼠标跨屏，键盘跟着切换','',t<9?t-6:t-9)
  at(960-120*close,526,.84+.08*k,()=>{
    displayAt(-511,0,.86,t,false,()=>{
      txt('Mac',0,0,132,white)
    })
    displayAt(955-465*k,-118+118*k,.86,t,true,()=>{
      if(t<9.72)txt('Windows',0,0,118,white)
      at(0,-9,pop(t,9.72,.42),()=>{
        sheet(804,346,'文档',true)
        const n=Math.floor(ramp(t,10.3,1.2)*6)
        txt('Hello!'.slice(0,n),-321,33,110,ink,'left',700)
        g.font='700 110px Arial';g.letterSpacing='0px'
        rect(-321+g.measureText('Hello!'.slice(0,n)).width, -32,6,126,blue)
      })
    })
    const x=-644+1098*cross+134*close,y=115-204*sin(cross*PI)
    if(cross>0&&cross<1)for(let i=9;i>=1;i--)
      at(x-33*i,y,.74,()=>arrow(0,0,.73,-.1,ice),0,.5-.05*i)
    point(x,y,.83,t-9.72)
  })
  at(957,927,.78,()=>keyboard(t>10.26&&t<11.55?11+Math.floor(t*5)%12:-1))
}
function two(t,paintLeft,paintRight){
  displayAt(482,541,.795,t,false,paintLeft)
  displayAt(1427,541,.826,t,true,paintRight)
  label(482,906,'Mac',orange);label(1427,906,'Windows',ice)
}
function clipboard(t){
  const move=ease(t,15.96,1.48), highlight=ease(t,12.59,1.04)
  caption(t<16?'在 Mac 上复制链接':'到 Windows 直接粘贴','',t<16?t-12:t-16)
  at(960+929*(1-move*2),517,1.27,()=>{
    displayAt(-731.5,0,.82,t,false,()=>{
      sheet(807,308,'浏览器')
      rect(-353,-29,706,113,'#e5ebf5',25)
      rect(-303,-9,610*highlight,74,'#a1cdff',4)
      txt(link,0,29,65)
      point(-310+highlight*620,78,.61,t-14.5)
    })
    displayAt(731.5,0,.82,t,true,()=>{
      sheet(842,376,'文档',true)
      lines(-360,47,652)
      if(t<19)rect(-358,-65,6,80,blue)
      at(0,-22,pop(t,19,.34),()=>txt(link,-360,0,70,blue,'left'))
    })
  })
  if(t<16.3)at(960,941,pop(t,13.77,.36)*(1-ease(t,15.58,.51)),()=>shortcut(0,0,.94,false,t-14.5))
  if(t>17)at(960,941,pop(t,17.46,.36),()=>shortcut(0,0,.85,true,t-19))
  passage(t,16.12,570,1390,537,lime)
}
// 关键词只出现在图片像素中。输入搜索词后，从历史条目取出同一张图。
function report(focus){
  rect(-342,-206,684,412,grad(-205,202,'#202849','#10162e'),23)
  for(let i=0;i<3;i++)circle(-307+i*21,-176,6,[fire,gold,lime][i])
  small('01   —   06',300,-168,19,ice,'right')
  rect(-307,-129,207*focus,85,gold,8)
  txt('访问量',-299,-84,63,focus>.36?ink:white,'left')
  txt('24,806',293,-82,68,white,'right',700,-3)
  for(let i=0;i<4;i++)rect(-298,12+i*50,596,1,'#536080')
  const v=[41,83,74,102,64,124,155,94,137,165,129,185]
  for(let i=0;i<v.length;i++)rect(-293+i*50,161-v[i],33,v[i],i>8?lime:ice,6)
}
function lens(x,y,r,c){
  halo(x,y,r,c,r*.23)
  path([x+r*.68,y+r*.68,x+r*1.53,y+r*1.53],c,.25*r)
}
function search(t){
  const filter=ease(t,24.17,.62), focus=ease(t,25,.44)
  const close=ease(t,25.64,.66), paste=ease(t,28.29,.73)
  if(t<28.6)caption(t<24.5?'只记得截图里的几个字？':'搜图片里的文字，就能找到原图','',t<24.5?t-20:t-24.5)
  else caption('复制原图，粘贴到文档','',t-28.6)
  at(960,622-175*close-560*paste,1,()=>{
    shade(-745,-375,1490,752,38,grad(-375,375,'#f9fafe','#d8dfed'))
    g.drawImage(logo,-688,-330,82,82)
    txt('剪贴板',-580,-285,53,ink,'left')
    rect(-291,-337,974,106,white,53)
    lens(-234,-289,21,blue)
    const n=Math.floor(3*ramp(t,21.86,1.65))
    txt(n?'访问量'.slice(0,n):'搜索剪贴板',-171,-282,52,n?ink:'#868da3','left',600)
    if(t>21.4&&t<24.4)rect(-174+52*n,-316,5,67,blue)
    for(const i of [-1,1]){
      at(i*(470+79*filter),44,.65*(1-filter),()=>{
        if(i===-1)at(0,0,2.69,()=>picture(t))
        else{
          rect(-330,-208,660,416,white,23)
          txt('Aa',-257,-62,117,blue,'left')
          lines(-248,42,478)
        }
      },0,1-filter)
    }
    if(!paste) {
      small('截图 008.png',0,252+57*filter,32,muted)
    }
  },0,1-close)
  if(paste>0){
    at(960,586,1,()=>{
      sheet(1340,728,'文档')
      txt('数据概览',-576,-180,68,ink,'left')
      lines(-576,-74,462)
      lines(-576,93,397)
    },0,paste)
  }
  at(960+262*paste,666-48*filter-30*close+49*paste,.635+.38*filter+.63*close-.63*paste,
    ()=>report(focus*(1-paste)))
  if(t<28.25){
    const k=ease(t,21,.72), j=ease(t,21.94,.55)
    point(1560-716*k+691*j,817-475*k+102*j+254*ease(t,24.75,1.25),.93,t-21.75)
  }
  if(t>26.3){
    const pressed=t>28.45
    at(960,996,pop(t,26.51,.37),()=>{
      rect(-158,-52,316,101,pressed?ink:white,24)
      txt(pressed?'⌘  V':'⌘  C',0,0,64,pressed?white:ink)
    },0,1-ease(t,30.69,.45))
  }
}
function bundle(){
  for(let i=2;i>=0;i--){
    at(0,0,1,()=>{
      rect(-66,-83,132,166,ink,14);rect(-62,-79,124,158,[white,ice,gold][i],11)
      for(let j=0;j<3;j++)rect(-42,-54+j*17,71,7,muted,6)
      rect(-71,4,125,51,fire,10)
      txt('PDF',-9,32,34,white)
    },i*.19,i===0?1:.97)
  }
}
function shelf(t){
  const open=pop(t,33.48,.44), drop=ease(t,34.03,1.01), done=ease(t,35.3,1.28)
  const take=ease(t,37.25,1.16), exit=ease(t,38.33,.53)
  const start=t<34?32:t<36.5?34:36.5
  caption(t<34?'拖住文件，晃一晃鼠标':t<36.5?'放进暂存抽屉':'在另一台电脑上拖出来','',t-start)
  function tray(pc){
    at(pc?-142:132,-6,open*(1-exit),()=>{
      sheet(545,391,'暂存抽屉',pc)
      if(pc&&done<1){
        txt(t<35?'等待文件':'正在接收',0,1,48,ink)
        rect(-190,80,380,14,'#cccee0',8);rect(-190,80,380*done,14,blue,7)
      }else if(!pc&&drop<.67)txt('将文件拖到这里',0,46,41,muted)
    })
  }
  two(t,()=>tray(false),()=>tray(true))
  const shake=sin((t-32.53)*26)*57*sin(PI*ramp(t,32.53,1.03))
  const x=241+shake+346*drop,y=527-76*sin(PI*drop)
  at(x,y,(.95-.12*drop)*(1-exit),()=>bundle())
  at(1310+380*take,528-69*sin(take*PI),.85*done,()=>bundle())
  const pass=ease(t,35,1.57)
  passage(t,35.15,711,1210,505,lime)
  point(mix(x+30,1347+380*take,pass),mix(y+40,567-69*sin(take*PI),pass),.72,t-37.25)
  if(t>38.8)at(1668,659,ease(t,38.8,.46),()=>{
    rect(-115,-31,230,63,'#0d1124cf',12)
    txt('文件.pdf',0,2,34,white)
  })
}
function remote(t){
  const enter=pop(t,40,.6), launch=ease(t,42.1,.84), zoom=ease(t,44.48,.96)
  caption(t<42.65?'打开另一台 Mac 上的应用':'和本机窗口并排用','',t<42.65?t-40:t-42.65)
  at(960,573,1.16+.08*zoom,()=>{
    displayAt(0,0,1,t,false,()=>{
      at(-234,2,.9,()=>{
        sheet(492,422,'本机文档')
        txt('笔记',-196,-63,52,ink,'left')
        lines(-196,2,373)
      })
      at(217,-3,.92*enter*(1-launch),()=>{
        sheet(506,402,'Mac mini')
        txt('远程应用',0,-77,37,muted)
        at(0,27,.41,()=>picture(t))
        txt('预览',0,137,37)
      })
      at(231,-1,.94*launch,()=>{
        sheet(482,423,'预览 · Mac mini')
        at(0,33,1.5+.31*zoom,()=>picture(t))
      })
      const k=ease(t,40.63,1.3)
      point(-282+491*k+zoom*123,124-112*k+zoom*89,.4,t-42.06)
    })
  })
  label(960,1015,'MacBook',ice)
}
function microphoneIcon(){
  rect(-55,-111,110,168,white,55)
  for(let j=0;j<4;j++)rect(-55,-63+j*22,34,9,'#223462',6)
  g.beginPath();g.arc(0,0,85,0,PI);g.strokeStyle=white;g.lineWidth=15;g.stroke()
  rect(-8,83,16,47,white);rect(-58,119,116,15,white,8)
}
function mic(t){
  const picked=ease(t,51.07,.26)
  const k=ease(t,48.66,.82), talk=ease(t,51.43,.42)
  caption(t<49?'共享 MacBook 的麦克风':t<52?'在另一台 Mac 选择 DeskFuse Mic':'这边说话，那边通话或录音','',t<49?t-47:t<52?t-49:t-52)
  const level=q=>talk*(.13+.32*Math.abs(sin(q*6))+.23*sin(q*11)**2+.31*cos(q*4.2)**4)
  at(441,564,1,()=>{
    displayAt(0,0,.72,t,false,()=>{
      rect(-352,-182,704,365,'#101830e8',32)
      for(let i=0;i<3;i++)halo(0,-23,98+i*26+level(t)*39,'#ffffff33',3)
      at(0,-30,.79,microphoneIcon)
      txt('共享本机麦克风',0,133,42,white)
    })
    label(0,339,'MacBook',orange)
  })
  at(1443,555,.86,()=>{
    sheet(894,549,'录音 · Mac mini')
    txt('输入设备',-370,-137,39,muted,'left')
    rect(-375,-88,750,134,picked?'#dbfee3':'#d7deee',19)
    txt('DeskFuse Mic',-331,-16,73,ink,'left',700,-3)
    if(picked)path([253,-22,279,4,332,-49],'#168450',12)
    const power=level(t-.15)
    for(let j=0;j<27;j++){
      const on=j<Math.round(27*power)
      rect(-378+28*j,114,19,75,on?(j>21?orange:'#2bb666'):'#c7cfdf',8)
    }
    if(t<52.6)at(0,0,1,()=>point(360-88*k,260-273*k,.78,t-51.1),0,1-ease(t,51.3,.5))
  })
  for(let i=0;i<20;i++){
    const h=6+143*level(t-i*.016)*Math.abs(cos(i*.79+t*11))
    rect(850+i*10,549-h/2,6,h,lime,4)
  }
  label(1443,903,'Mac mini',ice)
}
function finish(t){
  const k=ease(t,55.38,.53)
  at(960,453,k,()=>brand(-39,0,2.95,white))
  at(960,673,pop(t,56,.57),()=>txt('多台电脑，一起用。',45,0,102,white))
  at(960,851,ease(t,56.73,.58),()=>small(link,0,0,46,orange))
}
window.draw=(t,png)=>{
  g.save();g.lineJoin='round';g.lineCap='round'
  backdrop(t)
  if(t<6)opening(t)
  else if(t<12)input(t)
  else if(t<20)clipboard(t)
  else if(t<32)search(t)
  else if(t<40)shelf(t)
  else if(t<47)remote(t)
  else if(t<55.5)mic(t)
  else finish(t)
  g.restore()
  g.globalAlpha=.32;rect(0,0,W,H,texture);g.globalAlpha=1
  return png?canvas.toDataURL():canvas.toDataURL('image/jpeg',.976)
}
}
