import type { SidebarAgentStatus, SidebarTaskActivity } from './sidebarActivity';

export function TaskActivityIndicator({ task, status }: {
  task: SidebarTaskActivity; status: SidebarAgentStatus;
}) {
  const working = status === 'working';
  const unread = status === 'ready';
  return <>
    {working && <span className="task-row-spinner" title={task.status} aria-hidden="true" />}
    {unread && <span className="task-row-unread" title="Completed, unread" aria-hidden="true" />}
    <span className="sr-only">{unread ? 'Completed, unread' : task.status}</span>
  </>;
}
