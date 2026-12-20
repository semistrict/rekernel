import{i as e}from"./rolldown-runtime-9C0vUP4u.js";import{Kz as t,Lc as n,Rc as r,Ss as i,ZU as a,en as o,g as s,hc as c,iW as l,mc as u,p as d,rW as f,v as p,ys as m}from"./ownerWindow-CxRZkrUE.js";import{t as h}from"./FileDiff-B-CrCy3W.js";import{t as g}from"./DiffWorkerPoolProvider-m0YLYMw1.js";import"./PierreEntryIcon-M6vh4CCA.js";import{b as _,t as v}from"./ChatMarkdown-DEniiau4.js";import{W as y}from"./ReadOnlyThreadTimeline-s8mzn8Wj.js";var b=t(),x=e(f(),1),S=e(l(),1),C={userMessage:!0,leadingWhitespace:!0};function w(e){let t=(0,b.c)(52),{comment:l}=e,f=a(),w=o(),T=p(w),E=(0,x.use)(y),D,O,k,A,j,M;if(t[0]!==l||t[1]!==E.markdownCwd||t[2]!==E.skills||t[3]!==E.threadRef||t[4]!==E.workspaceRoot||t[5]!==T||t[6]!==f||t[7]!==w){let e=m(l);D=d(e,`review-comment:${l.id}`,void 0,f);let a,o,p,y;if(t[14]!==l||t[15]!==E.workspaceRoot||t[16]!==f){let e=r(l);O=`space-y-2 rounded-lg border border-border/70 bg-background/70 p-3`,p=`space-y-1`;let n;t[22]!==l.filePath||t[23]!==E.workspaceRoot?(n=_(l.filePath,E.workspaceRoot),t[22]=l.filePath,t[23]=E.workspaceRoot,t[24]=n):n=t[24],t[25]===n?y=t[26]:(y=(0,S.jsx)(`div`,{className:`text-xs font-medium text-foreground`,children:n}),t[25]=n,t[26]=y),a=`text-2xs text-muted-foreground`,o=c(e,f),t[14]=l,t[15]=E.workspaceRoot,t[16]=f,t[17]=O,t[18]=a,t[19]=o,t[20]=p,t[21]=y}else O=t[17],a=t[18],o=t[19],p=t[20],y=t[21];let b;t[27]!==l.rangeLabel||t[28]!==f?(b=u(l.rangeLabel,f),t[27]=l.rangeLabel,t[28]=f,t[29]=b):b=t[29];let x;t[30]!==b||t[31]!==a||t[32]!==o?(x=(0,S.jsxs)(`div`,{className:a,children:[o,` ·`,` `,b]}),t[30]=b,t[31]=a,t[32]=o,t[33]=x):x=t[33],t[34]!==x||t[35]!==p||t[36]!==y?(k=(0,S.jsxs)(`div`,{className:p,children:[y,x]}),t[34]=x,t[35]=p,t[36]=y,t[37]=k):k=t[37],t[38]!==l||t[39]!==E.markdownCwd||t[40]!==E.skills||t[41]!==E.threadRef?(A=l.text.length>0&&(0,S.jsx)(`div`,{className:`wrap-break-word text-sm`,children:(0,S.jsx)(v,{text:l.text,cwd:E.markdownCwd,threadRef:E.threadRef??void 0,skills:E.skills,parseRawHtml:!1,lineBreaks:!0,extensions:n(l)?C:void 0})}),t[38]=l,t[39]=E.markdownCwd,t[40]=E.skills,t[41]=E.threadRef,t[42]=A):A=t[42],j=e.length===0&&l.diff.trim().length>0&&(0,S.jsx)(v,{text:i(l.fenceLanguage??`diff`,l.diff),cwd:E.markdownCwd,threadRef:E.threadRef??void 0,skills:E.skills,className:`text-foreground`}),M=D?.kind===`files`&&(0,S.jsx)(g,{children:D.files.map(e=>(0,S.jsx)(h,{fileDiff:e,options:{collapsed:!1,diffStyle:`unified`,theme:T,themeType:w,preferredHighlighter:`highlights`,unsafeCSS:`
[data-diffs-header],
[data-diff],
[data-file],
[data-error-wrapper],
[data-virtualizer-buffer] {
  --diffs-header-font-family: var(--font-sans) !important;
  --diffs-font-family: var(--font-mono) !important;
  --diffs-bg: var(--code-background) !important;
  --diffs-light-bg: var(--code-background) !important;
  --diffs-dark-bg: var(--code-background) !important;
  --diffs-token-light-bg: transparent;
  --diffs-token-dark-bg: transparent;

  /* Gutter, context, and row tints all derive from the code surface the diff
     body sits on. Mixing from the canvas leaves the gutter looking unthemed
     when a palette separates the two. */
  --diffs-bg-context-override: color-mix(in srgb, var(--code-background) 97%, var(--code-foreground));
  --diffs-bg-hover-override: color-mix(in srgb, var(--code-background) 94%, var(--code-foreground));
  --diffs-bg-separator-override: color-mix(
    in srgb,
    var(--code-background) 95%,
    var(--code-foreground)
  );
  --diffs-bg-buffer-override: color-mix(in srgb, var(--code-background) 90%, var(--code-foreground));

  --diffs-bg-addition-override: light-dark(
    color-mix(in srgb, var(--code-background) calc(50% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-addition)),
    color-mix(in srgb, var(--code-background) calc(70% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-addition))
  );
  --diffs-bg-addition-number-override: light-dark(
    color-mix(in srgb, var(--code-background) calc(35% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-addition)),
    color-mix(in srgb, var(--code-background) calc(60% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-addition))
  );
  --diffs-bg-addition-hover-override: color-mix(in srgb, var(--code-background) 85%, var(--diff-addition));
  /* Pierre resolves emphasis on the host, before the diff's overrides can inherit. */
  /* Light emphasis stays above t3-light's readable syntax luminance floor. */
  --diffs-bg-addition-emphasis: light-dark(
    rgb(from var(--diffs-addition-base) r g b / 15%),
    rgb(from var(--diffs-addition-base) r g b / calc(20% + var(--appearance-contrast-boost, 0%) / 4))
  );

  --diffs-bg-deletion-override: light-dark(
    color-mix(in srgb, var(--code-background) calc(50% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-deletion)),
    color-mix(in srgb, var(--code-background) calc(70% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-deletion))
  );
  --diffs-bg-deletion-number-override: light-dark(
    color-mix(in srgb, var(--code-background) calc(35% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-deletion)),
    color-mix(in srgb, var(--code-background) calc(60% - var(--appearance-contrast-boost, 0%) / 4), var(--diff-deletion))
  );
  --diffs-bg-deletion-hover-override: color-mix(
    in srgb,
    var(--code-background) 85%,
    var(--diff-deletion)
  );
  --diffs-bg-deletion-emphasis: light-dark(
    rgb(from var(--diffs-deletion-base) r g b / 15%),
    rgb(from var(--diffs-deletion-base) r g b / calc(20% + var(--appearance-contrast-boost, 0%) / 4))
  );

  background-color: var(--diffs-bg) !important;
  color: var(--code-foreground) !important;
}

/* The library's change-icon colors are tuned for dark canvases; light mode takes the app's darker tokens. */
[data-change-icon="new"] {
  color: var(
    --diff-added-icon,
    light-dark(var(--diff-addition-foreground), var(--diffs-addition-base))
  ) !important;
}
[data-change-icon="deleted"] {
  color: light-dark(var(--diff-deletion-foreground), var(--diffs-deletion-base)) !important;
}
/* The page sets --diff-modified-icon to a muted T3 blue, so the common case stays quiet. */
[data-change-icon="change"],
[data-change-icon="rename-pure"],
[data-change-icon="rename-changed"] {
  color: var(
    --diff-modified-icon,
    light-dark(var(--info-foreground), var(--diffs-modified-base))
  ) !important;
}
`}},s(e)))}),t[0]=l,t[1]=E.markdownCwd,t[2]=E.skills,t[3]=E.threadRef,t[4]=E.workspaceRoot,t[5]=T,t[6]=f,t[7]=w,t[8]=D,t[9]=O,t[10]=k,t[11]=A,t[12]=j,t[13]=M}else D=t[8],O=t[9],k=t[10],A=t[11],j=t[12],M=t[13];let N;t[43]===D?N=t[44]:(N=D?.kind===`raw`&&(0,S.jsx)(`pre`,{className:`overflow-x-auto rounded-md bg-muted/40 p-2 text-xs`,children:D.text}),t[43]=D,t[44]=N);let P;return t[45]!==O||t[46]!==k||t[47]!==A||t[48]!==j||t[49]!==M||t[50]!==N?(P=(0,S.jsxs)(`div`,{className:O,children:[k,A,j,M,N]}),t[45]=O,t[46]=k,t[47]=A,t[48]=j,t[49]=M,t[50]=N,t[51]=P):P=t[51],P}export{w as default};
