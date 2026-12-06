import {createAppProjectStore,mountBinaryStudio} from './binary-studio.mjs';
import {installAssessments} from './assessments.mjs';
import manifest from './app.json' with {type:'json'};

const projectStore = createAppProjectStore({resource:manifest.id, name:manifest.name, maxBytes:32 * 1024 * 1024});
const accountingStore = createAppProjectStore({resource:'accounting', name:'Accounting', maxBytes:32 * 1024 * 1024});

export function mount(host) {
  const studio = mountBinaryStudio(host, {
    name:manifest.name, extension:manifest.extension, openExtensions:[manifest.extension],
    browserSession:true, scopedStorage:true, projectStore, branchApp:manifest.id, showProjectReference:true,
    managedRecord:host.w.recordContext,
  });
  if (host.session().public.kind === 'registered') {
    const controller = new AbortController();
    const dispose = studio.dispose;
    studio.dispose = () => { controller.abort(); dispose(); };
    studio.ready.then(async () => {
      const context = await host.storage.workspaceFileContext();
      if (controller.signal.aborted || !context.valid()) return;
      installAssessments(studio, context, controller.signal);
      const {installBeneficiaryCustody} = await import('./beneficiary-custody.mjs');
      installBeneficiaryCustody(studio,context,controller.signal,manifest.id);
      const {installVendorBillReview} = await import('./vendor-bill-review.mjs');
      installVendorBillReview(studio,context,controller.signal,manifest.id);
      const {installResidentRepairs} = await import('./resident-repairs.mjs');
      installResidentRepairs(studio, context, controller.signal, 'property');
      const {installVacantProperty} = await import('./vacant-property.mjs');
      installVacantProperty(studio, context, controller.signal, true);
      const {installTeamMaintenance} = await import('./native/team-maintenance.mjs');
      await installTeamMaintenance(studio, context, controller.signal, projectStore, accountingStore);
    }).catch(error => {
      if (!controller.signal.aborted && ![403,404].includes(error.status)) console.warn('Team maintenance unavailable.',error.message);
    });
  }
  return studio;
}
