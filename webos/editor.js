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
import {createStore} from '../src/core/store.js';
import {createMemoryBackend} from '../src/core/backend.js';
import {exportBackup,validateBackup} from '../src/core/backup.js';
import {startBookkeeping} from '../src/bookkeeping.js';
import {setMoneyDefaults} from '../src/core/money.js';
import {buildShell} from '../src/ui/shell.js';
import {startViews} from '../src/ui/viewhost.js';
import {initTheme} from '../src/ui/theme.js';
import {replaceProjectFiles,projectFile} from '../src/files.js';

const references=collections=>Object.values(collections).flat().flatMap(r=>r.attachments??[]);
window.mountJsonProject({app:'property-management',version:1,async prepare(doc,identity){
  let seed={},blobs=new Map();
  if(doc){
    const result=validateBackup(doc);
    if(!result.ok) throw Error(result.error);
    if(Object.values(doc.collections).some(rows=>!Array.isArray(rows)) ||
       result.count!==Object.values(doc.collections).reduce((n,rows)=>n+rows.length,0)) throw Error('Invalid Property Management backup.');
    const collections=result.byCollection;
    for(const rows of Object.values(collections)) if(new Set(rows.map(r=>r.id)).size!==rows.length)throw Error('Invalid duplicate record.');
    const properties=new Set((collections.properties??[]).map(r=>r.id));
    const units=new Map((collections.units??[]).map(r=>[r.id,r.propertyId]));
    if([...units.values()].some(id=>!properties.has(id)) || (collections.leases??[]).some(l=>!units.has(l.unitId) || units.get(l.unitId)!==l.propertyId)) {
      throw Error('Invalid property or unit association.');
    }
    blobs=window.projectAttachments.unpack(references(collections),doc.files);
    seed={settings:result.settings,collections};
  }
  const store=createStore({backend:createMemoryBackend(seed)});
  await store.init();
  let shell,views,unsubscribe,stopAccounting;
  return {
    activate(changed){
      app.env='webos';app.store=store;app.user={uuid:identity.owner,username:identity.displayName};
      replaceProjectFiles(blobs);initTheme();setMoneyDefaults({currency:store.state.settings.currency});
      history.replaceState({},'',location.pathname+location.search+'#/properties');
      shell=buildShell();document.querySelector('#app').replaceChildren(shell.root);views=startViews(shell.main);
      stopAccounting=startBookkeeping(store,{today:app.today});
      unsubscribe=store.subscribe(names=>{
        if(names.has('settings'))setMoneyDefaults({currency:store.state.settings.currency});
        if([...names].some(n=>n!=='sync'))changed();
      });
    },
    dispose(){stopAccounting();unsubscribe();views.dispose();shell.dispose();},
    async snapshot(){
      const backup=structuredClone(exportBackup(store));
      return {...backup,files:await window.projectAttachments.pack(references(backup.collections),projectFile)};
    },
  };
}});
