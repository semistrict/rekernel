import{i as e}from"./rolldown-runtime-9C0vUP4u.js";import{$U as t,Gk as n,Kz as r,QU as i,Qu as a,ZU as o,a as s,ej as c,ft as l,iW as u,ij as d,jo as f,lt as p,md as m,nu as h,r as g,rW as _}from"./ownerWindow-CxRZkrUE.js";import{r as v}from"./filePreview-4giV_YJz.js";var y=r(),b=e(_(),1),x=e(u(),1),S=`flex h-10 min-h-10 shrink-0 items-center gap-2 border-b border-border/60 bg-background px-3 in-data-[preview-panel-mode=inline]:mb-3 in-data-[preview-panel-mode=inline]:h-7 in-data-[preview-panel-mode=inline]:min-h-7 in-data-[preview-panel-mode=inline]:border-b-transparent`,C=`data-file-link-reveal`,w=`
  ${s}

  diffs-container {
    --diffs-bg: var(--code-background, var(--background)) !important;
    --diffs-light-bg: var(--code-background, var(--background)) !important;
    --diffs-dark-bg: var(--code-background, var(--background)) !important;
    background-color: var(--code-background, var(--background)) !important;
    color: var(--code-foreground, var(--foreground)) !important;
  }

  /* Tint through --diffs-line-bg, not background-color. The editor paints row
     tints on a layer below its text selection; a background on the row itself
     covers the selection and makes selected text on this line invisible. */
  [${C}][data-line] {
    --diffs-line-bg: light-dark(
      color-mix(
        in lab,
        var(--diffs-computed-diff-line-bg) 82%,
        var(--diffs-bg-selection-override, var(--diffs-selection-base))
      ),
      color-mix(
        in lab,
        var(--diffs-computed-diff-line-bg) 75%,
        var(--diffs-bg-selection-override, var(--diffs-selection-base))
      )
    ) !important;
  }

  [${C}][data-column-number] {
    background-color: light-dark(
      color-mix(
        in lab,
        var(--diffs-computed-diff-line-bg) 75%,
        var(--diffs-bg-selection-number-override, var(--diffs-selection-base))
      ),
      color-mix(
        in lab,
        var(--diffs-computed-diff-line-bg) 60%,
        var(--diffs-bg-selection-number-override, var(--diffs-selection-base))
      )
    ) !important;
    color: var(--diffs-selection-number-fg) !important;
  }
`;function T(e){let t=(0,y.c)(11),n=e.pressed,r=e.disabled??!1,i=r&&e.focusableWhenDisabled===!0,a;t[0]!==r||t[1]!==i||t[2]!==n||t[3]!==e.children||t[4]!==e.disabled||t[5]!==e.label||t[6]!==e.onPress?(a=n===void 0?(0,x.jsx)(m,{type:`button`,className:`shrink-0`,disabled:r&&!i,"aria-disabled":i||void 0,onClick:i?void 0:e.onPress,"aria-label":e.label,variant:`ghost`,size:`icon-sm`,children:e.children}):(0,x.jsx)(p,{className:`shrink-0`,pressed:n,disabled:e.disabled??!1,onPressedChange:e.onPress,"aria-label":e.label,variant:`ghost`,size:`sm`,children:e.children}),t[0]=r,t[1]=i,t[2]=n,t[3]=e.children,t[4]=e.disabled,t[5]=e.label,t[6]=e.onPress,t[7]=a):a=t[7];let o;return t[8]!==e.label||t[9]!==a?(o=(0,x.jsx)(h,{render:a,label:e.label}),t[8]=e.label,t[9]=a,t[10]=o):o=t[10],o}function E(e){let t=(0,y.c)(2),n;return t[0]===e.children?n=t[1]:(n=(0,x.jsx)(`div`,{role:`status`,className:`shrink-0 border-b border-warning/20 bg-warning-surface px-3 py-1.5 text-2xs text-warning-foreground`,children:e.children}),t[0]=e.children,t[1]=n),n}function D(e){let t=(0,y.c)(8),n=i(),r;t[0]===n?r=t[1]:(r=n({$_hash:`ae5369a4ed8ad286`,$_tree:`Loading file`}),t[0]=n,t[1]=r);let o;t[2]===e.className?o=t[3]:(o=f(`flex min-h-0 flex-1 items-center justify-center text-muted-foreground`,e.className),t[2]=e.className,t[3]=o);let s;t[4]===Symbol.for(`react.memo_cache_sentinel`)?(s=(0,x.jsx)(a,{size:`lg`}),t[4]=s):s=t[4];let c;return t[5]!==r||t[6]!==o?(c=(0,x.jsx)(`div`,{role:`status`,"aria-label":r,className:o,children:s}),t[5]=r,t[6]=o,t[7]=c):c=t[7],c}function O(e){let t=(0,y.c)(8),{src:r,sizeBytes:i}=e,a=o(),s=l(),[c,u]=(0,b.useState)(),d,f;t[0]!==i||t[1]!==r?(d=()=>{if((i??0)>0||!r)return;let e=new AbortController;return v(r,e.signal).then(t=>{e.signal.aborted||u(t)}),()=>e.abort()},f=[r,i],t[0]=i,t[1]=r,t[2]=d,t[3]=f):(d=t[2],f=t[3]),(0,b.useEffect)(d,f);let p=(i||c)??0,m;return t[4]!==s||t[5]!==a||t[6]!==p?(m=p>0?(0,x.jsx)(`p`,{className:`text-muted-foreground tabular-nums`,children:n(p,a,s)}):null,t[4]=s,t[5]=a,t[6]=p,t[7]=m):m=t[7],m}function k(e){let n=(0,y.c)(15),r=e.onLoadAnyway??e.onRetry,i;n[0]===e.message?i=n[1]:(i=(0,x.jsx)(`p`,{className:`text-destructive`,children:e.message}),n[0]=e.message,n[1]=i);let a;n[2]!==e.downloadSize||n[3]!==e.onLoadAnyway?(a=e.onLoadAnyway&&e.downloadSize?(0,x.jsx)(O,{...e.downloadSize},e.downloadSize.src):null,n[2]=e.downloadSize,n[3]=e.onLoadAnyway,n[4]=a):a=n[4];let o;n[5]!==i||n[6]!==a?(o=(0,x.jsxs)(`div`,{className:`space-y-1`,children:[i,a]}),n[5]=i,n[6]=a,n[7]=o):o=n[7];let s;n[8]!==r||n[9]!==e.actions||n[10]!==e.onLoadAnyway?(s=r||e.actions?(0,x.jsxs)(`div`,{className:`flex items-center gap-1`,children:[r?(0,x.jsx)(m,{type:`button`,size:`xs`,variant:`outline`,onClick:r,children:e.onLoadAnyway?(0,x.jsx)(t,{_hash:`e94ce5cca0d498b3`,children:`Load anyway`}):(0,x.jsx)(t,{_hash:`be1da3273ffdb5bd`,children:`Try again`})}):null,e.actions]}):null,n[8]=r,n[9]=e.actions,n[10]=e.onLoadAnyway,n[11]=s):s=n[11];let c;return n[12]!==o||n[13]!==s?(c=(0,x.jsxs)(`div`,{role:`alert`,className:`flex min-h-0 flex-1 flex-col items-center justify-center gap-3 px-6 text-center text-xs leading-relaxed`,children:[o,s]}),n[12]=o,n[13]=s,n[14]=c):c=n[14],c}function A(e){return e.defaultPrevented||e.nativeEvent.isComposing?!1:(c(navigator.platform)?e.metaKey&&!e.ctrlKey:e.ctrlKey&&!e.metaKey)&&!e.shiftKey&&!e.altKey&&d(e).has(`a`)&&g(e.target)&&e.currentTarget.contains(e.target)}function j(e){let t=e.nativeEvent.composedPath()[0];!A(e)||t&&g(t)&&t.matches(`input, textarea`)||(e.preventDefault(),e.currentTarget.ownerDocument.getSelection()?.selectAllChildren(e.currentTarget))}export{k as a,A as c,T as i,j as l,w as n,D as o,S as r,E as s,C as t};
