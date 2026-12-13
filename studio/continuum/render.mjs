// Run from repo root after score.py. Parallel deterministic Canvas capture.
import { createRequire } from 'node:module'
import { readFileSync, writeFileSync, mkdirSync, existsSync } from 'node:fs'
import { createServer } from 'node:http'
const out='artifacts/continuum'
const {chromium}=createRequire(process.cwd()+'/'+out+'/package.json')('playwright-core')
const preview=process.argv.includes('--preview')
const frames=preview?[1,5,10.8,16,23,27,30,35,39,46,55,59].map(b=>30*b):Array.from({length:1920},(_,i)=>i)
const dir=out+(preview?'/proofs':'/frames')
mkdirSync(dir,{recursive:true})
const html='<style>body{margin:0}</style><canvas width="1920" height="1080"></canvas><script>'+readFileSync('studio/continuum/film.js','utf8')+'</script>'
const icon=readFileSync('DeskFuseApp/Resources/DeskFuse-icon-1024.png')
const server=createServer((req,res)=>{
  if(req.method==='POST'){
    const chunks=[]
    req.on('data',x=>chunks.push(x)).on('end',()=>{
      const i=Number(req.url.slice(1))
      writeFileSync(dir+'/'+String(i).padStart(4,'0')+(preview?'.png':'.jpg'),Buffer.concat(chunks))
      res.end('ok')
    })
  }else if(req.url==='/icon'){res.setHeader('content-type','image/png');res.end(icon)}
  else{res.setHeader('content-type','text/html;charset=utf-8');res.end(html)}
})
server.listen(0,'127.0.0.1')
const browser=await chromium.launch({channel:'chrome',args:['--disable-gpu','--disable-background-timer-throttling']})
try {
  await Promise.all(Array.from({length:preview?1:4},async()=>{
    const page=await browser.newPage()
    await page.goto('http://127.0.0.1:'+server.address().port)
    await page.evaluate(async()=>{await mark.decode();await document.fonts.ready})
    while(frames.length){
      const i=frames.shift()
      if(process.argv.includes('--resume')&&existsSync(dir+'/'+String(i).padStart(4,'0')+'.jpg'))continue
      await page.evaluate(async([i,preview])=>{
        frame(i/30)
        const body=await new Promise(resolve=>canvas.toBlob(resolve,preview?'image/png':'image/jpeg',.975))
        await fetch('/'+i,{method:'POST',body})
      },[i,preview])
      if(i%120===0)console.log(i)
    }
  }))
}finally{await browser.close();server.close()}
