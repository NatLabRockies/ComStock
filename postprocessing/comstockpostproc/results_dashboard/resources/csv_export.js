// ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
// See top level LICENSE.txt file for license terms.
/* The CSV button of the release page's charts: it saves the rows of a published CSV file that a
   chart is drawn from. Each saved line is a line of the published file: the same header, the same
   order and the same text for every value. A reader can thus find the rows in the file, and two
   copies of one number never disagree.

   The page holds the rows of each published file in its own data (D.byDim, D.amiProfiles and so
   on), with its own field names. D.csvFiles comes from release_package._page_csv. For each file
   that a chart is drawn from, it gives where the page holds the rows, and for each column: the
   field of a page row that it comes from, the map of a computed column (a run key to the name of
   its release), and how pandas writes the column. A chart gives the page rows that it is drawn
   from (its copy.rows), and csvExport writes them as lines of their file.

   dashboard.build puts this file in the page before dashboard.js. It uses no DOM, so the tests run
   it in Node (test_results_dashboard_release_page.py). */

/* Rehydrate a columnar, dictionary-encoded frame (dashboard._pack_frame) into the array of objects
   the renderer expects. Packed, it is about a third the size: as an array of objects the repeated
   key names alone were larger than the numbers they labelled. */
function unpackFrame(P){
  if(!P || !P.n) return [];
  const out=new Array(P.n);
  for(let i=0;i<P.n;i++){
    const o={};
    P.sCols.forEach((c,j)=>{ const k=P.s[j][i]; o[c]=k<0?null:P.dict[c][k]; });
    P.nCols.forEach((c,j)=>{ o[c]=P.v[j][i]; });
    out[i]=o;
  }
  return out;
}

/* The release page packs the AMI profiles and load duration curves of each region the same way
   (dashboard._release_payload): it carries the rows of every release whole, for the CSV button.
   Rehydrated in place, once, before anything reads them. */
function unpackAmi(D){
  ["amiProfiles","amiLdc"].forEach(k=>{
    const byRegion=D[k];
    if(!byRegion) return;
    Object.keys(byRegion).forEach(region=>{
      const P=byRegion[region];
      if(P && !Array.isArray(P)) byRegion[region]=unpackFrame(P);
    });
  });
}

/* A float as Python writes it (repr), which is how pandas writes a float column: the shortest
   digits that give the same number again, in plain notation from 1e-4 up to 1e16 and in
   exponent notation outside that range ("8.54211e-06", "1e+16"), always with a decimal point in
   plain notation ("100.0"). JavaScript finds the same shortest digits; only the notation
   differs ("0.00000854211", "1e-7", "100"). */
function pyFloat(x){
  if(typeof x!=="number") x=Number(x);
  if(Number.isNaN(x)) return "nan";
  if(!Number.isFinite(x)) return x>0?"inf":"-inf";
  if(x===0) return Object.is(x,-0)?"-0.0":"0.0";
  const sign=x<0?"-":"", s=String(Math.abs(x));
  const e=s.indexOf("e");
  const mant=e<0?s:s.slice(0,e), exp=e<0?0:Number(s.slice(e+1));
  const dot=mant.indexOf(".");
  const intPart=dot<0?mant:mant.slice(0,dot), all=intPart+(dot<0?"":mant.slice(dot+1));
  const lead=all.length-all.replace(/^0+/,"").length;
  const digits=all.slice(lead).replace(/0+$/,"");
  // The value is 0.<digits> x 10^point.
  const point=intPart.length-lead+exp;
  if(point<=-4 || point>16){
    const p=point-1;
    return sign+digits[0]+(digits.length>1?"."+digits.slice(1):"")
      +"e"+(p<0?"-":"+")+String(Math.abs(p)).padStart(2,"0");
  }
  if(point<=0) return sign+"0."+"0".repeat(-point)+digits;
  if(point>=digits.length) return sign+digits+"0".repeat(point-digits.length)+".0";
  return sign+digits.slice(0,point)+"."+digits.slice(point);
}

// One CSV field as Python's csv module writes it (QUOTE_MINIMAL).
function csvField(s){
  s=String(s);
  return /[",\r\n]/.test(s) ? `"${s.replace(/"/g,'""')}"` : s;
}

// One value in the format of its column (release_package._csv_format). Blank where there is none.
function csvValue(v, format){
  if(v===null || v===undefined) return "";
  if(format==="float"){
    const x=typeof v==="number"?v:Number(v);
    return v==="" || Number.isNaN(x) ? "" : pyFloat(x);
  }
  if(format==="int"){
    const x=typeof v==="number"?v:Number(v);
    return v==="" || !Number.isFinite(x) ? "" : String(Math.round(x));
  }
  if(format==="bool"){
    if(v===true || v===1 || v==="True" || v==="true") return "True";
    if(v===false || v===0 || v==="False" || v==="false") return "False";
    return "";
  }
  return csvField(v);
}

/* The CSV lines of page rows. `tables` gives the page tables that are kept unpacked outside D
   (the design parameters, the EUI percentiles and the heating fuels), by their name in D.
   index: every page row of every file, in the order of its file, built at the first use. */
function csvExport(D, tables){
  const files=D.csvFiles||{};
  let index=null;
  const rowsOf=(spec, part)=>{
    const t=(tables||{})[spec.table]||D[spec.table];
    const rows=part===null||part===undefined ? t : (t||{})[part];
    return Array.isArray(rows) ? rows : [];
  };
  const build=()=>{
    index=new Map();
    Object.entries(files).forEach(([file, spec])=>{
      let i=0;
      (spec.parts||[null]).forEach(part=>rowsOf(spec, part).forEach(row=>{
        if(!index.has(row)) index.set(row, {file, i:i++, part, row});
      }));
    });
  };
  const cell=(spec, col, row, part)=>{
    if(col.value!==undefined) return csvField(col.value);
    let v=row[col.src];
    if(v===undefined && col.src===spec.partField) v=part;
    if(col.map){
      const k=v===null||v===undefined ? "" : String(v);
      return csvField(Object.prototype.hasOwnProperty.call(col.map, k) ? col.map[k] : "");
    }
    return csvValue(v, col.format);
  };
  const header=spec=>spec.columns.map(c=>csvField(c.name)).join(",");
  const line=(spec, h)=>spec.columns.map(c=>cell(spec, c, h.row, h.part)).join(",");
  const hits=rows=>{
    if(!index) build();
    return (rows||[]).map(r=>index.get(r)).filter(Boolean);
  };
  return {
    // The published file that these page rows come from, or null.
    fileOf(rows){ const h=hits(rows); return h.length ? h[0].file : null; },
    /* The rows as the text of a CSV file: the header, then each row once, in the order of the
       file. A chart is drawn from one file; a row of another file is left out. */
    text(rows){
      const h=hits(rows);
      if(!h.length) return null;
      const file=h[0].file, spec=files[file], seen=new Set();
      const mine=h.filter(x=>x.file===file && !seen.has(x.i) && seen.add(x.i)).sort((a,b)=>a.i-b.i);
      return {file, rows:mine.length,
              text:[header(spec)].concat(mine.map(x=>line(spec, x))).join("\n")+"\n"};
    },
    // Every row of a file: the whole published file again (the tests compare the two).
    fullText(file){
      const spec=files[file];
      if(!spec) return null;
      const lines=[header(spec)];
      (spec.parts||[null]).forEach(part=>rowsOf(spec, part).forEach(row=>
        lines.push(line(spec, {row, part}))));
      return lines.join("\n")+"\n";
    },
  };
}

/* The name of a saved CSV: the published file, then the chart's title, without the characters
   that a file name cannot have. */
function csvFileName(file, title){
  const stem=String(file||"data").replace(/\.csv$/i, "");
  const t=String(title||"").replace(/[–—]/g, "-").replace(/²/g, "2")
    .replace(/·/g, " ").replace(/\//g, " per ").replace(/[\\:*?"<>|\u0000-\u001f]+/g, " ")
    .replace(/\s+/g, " ").trim();
  return (t ? `${stem} - ${t}` : stem).slice(0, 180).trim()+".csv";
}

if(typeof module!=="undefined" && module.exports)
  module.exports={unpackFrame, unpackAmi, pyFloat, csvField, csvValue, csvExport, csvFileName};
