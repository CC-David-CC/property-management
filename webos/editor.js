import '../src/styles/tokens.css';
import '../src/styles/base.css';
import '../src/styles/components.css';
import '../src/styles/shell.css';
import '../src/styles/views.css';
import '../src/styles/rentals.css';
import '../src/styles/leases.css';
import '../src/styles/leasing.css';
import '../src/styles/accounting.css';
import '../src/styles/maintenance.css';
import '../src/styles/workspace.css';
import '../src/styles/reports.css';
import '../src/styles/print.css';
import {app} from '../src/app.js';
import {startBookkeeping} from '../src/bookkeeping.js';
import {setMoneyDefaults} from '../src/core/money.js';
import {h} from '../src/ui/dom.js';
import {buildShell} from '../src/ui/shell.js';
import {startViews} from '../src/ui/viewhost.js';
import {initTheme} from '../src/ui/theme.js';
import {replaceProjectFiles,projectFile} from '../src/files.js';
import {newBook,openPortfolio,savePortfolio,validBookName} from './project.js';
import {showPortfolio} from './portfolio-dialog.js';

window.mountJsonProject({app:'property-management',version:1,async prepare(doc,identity){
  const codec=window.projectAttachments;
  const {books,activeId,blobs}=await openPortfolio(doc,codec);
  let current=books.find(book=>book.id===activeId);
  let shell,views,portfolioButton,changed,switching=false,disposed=false;
  const subscriptions=[];

  function updateCurrency(){
    const currency=current.store.state.settings.currency;
    setMoneyDefaults({currency});
    portfolioButton.textContent='Portfolio · '+currency;
    portfolioButton.title=`Open portfolio (current book: ${current.name})`;
  }

  function watch(book){
    const unsubscribe=book.store.subscribe(names=>{
      if(book===current && names.has('settings')) updateCurrency();
      if([...names].some(name=>name!=='sync')) changed();
    });
    const stopAccounting=startBookkeeping(book.store,{today:app.today});
    subscriptions.push(unsubscribe,stopAccounting);
  }

  function draw(){
    views?.dispose();
    shell?.dispose();
    app.store=current.store;
    history.replaceState({},'',location.pathname+location.search+'#/properties');
    portfolioButton=h('button.btn.sm',{type:'button','aria-label':'Portfolio',onClick:openBooks});
    updateCurrency();
    shell=buildShell({portfolioButton});
    document.querySelector('#app').replaceChildren(shell.root);
    views=startViews(shell.main);
  }

  async function moveTo(resolveBook,close){
    if(switching) return;
    switching=true;
    try{
      if(!await views.canLeave() || disposed) return;
      const book=await resolveBook();
      if(disposed) return;
      if(!books.includes(book)){
        books.push(book);
        watch(book);
      }
      current=book;
      close();
      draw();
      changed();
    }finally{
      switching=false;
    }
  }

  function openBooks(){
    showPortfolio({
      books:()=>books,active:()=>current,
      switchBook:(id,close)=>moveTo(()=>books.find(book=>book.id===id),close),
      addBook:(name,currency,close)=>moveTo(()=>newBook(name,currency),close),
      renameBook:(id,name)=>{
        if(!validBookName(name)) return;
        books.find(book=>book.id===id).name=name;
        updateCurrency();
        changed();
      },
    });
  }

  return {
    activate(onChange){
      changed=onChange;
      app.env='webos';app.user={uuid:identity.owner,username:identity.displayName};
      replaceProjectFiles(blobs);initTheme();
      draw();
      books.forEach(watch);
    },
    openRecord({book,id}){
      const selected=books.find(item=>item.id===book) || (book==='main' && books.length===1 ? books[0] : null);
      if (!selected || !selected.store.all('properties').some(property=>property.id===id)) return false;
      if (current!==selected) {
        current=selected;
        draw();
      }
      location.hash='#/properties/'+encodeURIComponent(id);
      return true;
    },
    dispose(){
      disposed=true;
      for(const stop of subscriptions) stop();
      views.dispose();
      shell.dispose();
    },
    snapshot:()=>savePortfolio(books,current.id,codec,projectFile),
  };
}});
