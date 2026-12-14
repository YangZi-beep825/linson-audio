package io.github.linson.audio;

import com.google.android.gms.wearable.DataEvent;
import com.google.android.gms.wearable.DataEventBuffer;
import com.google.android.gms.wearable.WearableListenerService;

public final class ReceiveService extends WearableListenerService {
    @Override public void onDataChanged(DataEventBuffer events) {
        for (DataEvent event : events) {
            if (event.getType() == DataEvent.TYPE_CHANGED
                    && Transfer.isIncoming(event.getDataItem().getUri())) {
                Transfer.incoming(this);
                return;
            }
        }
    }
}
