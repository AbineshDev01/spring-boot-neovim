-- The part of the MongoDB helper (see mongo_helper.lua) that writes edited documents.
return [=[

final class MongoChanges {
    /**
     * { changes: [{ db, collection, filter, and update or nothing to delete, or only document to insert }] }.
     * All or nothing: in a transaction, or on a standalone server, which has none, checked first and taken
     * back when one fails.
     */
    static void apply(boolean transactions, BsonDocument spec, Document result) {
        List<BsonDocument> changes = new ArrayList<>();
        for (BsonValue change : spec.getArray("changes")) {
            changes.add(change.asDocument());
        }
        Deque<Runnable> undo = new ArrayDeque<>();
        try (ClientSession session = NvimMongoHelper.session()) {
            if (transactions) {
                session.startTransaction();
            } else {
                for (int i = 0; i < changes.size(); i++) {
                    if (changes.get(i).containsKey("filter")) {
                        before(session, changes.get(i), i);
                    }
                }
            }
            try {
                for (int i = 0; i < changes.size(); i++) {
                    write(session, changes.get(i), i, undo);
                }
                if (transactions) {
                    session.commitTransaction();
                }
            } catch (RuntimeException e) {
                if (transactions) {
                    if (session.hasActiveTransaction()) {
                        session.abortTransaction();
                    }
                } else {
                    try {
                        while (!undo.isEmpty()) {
                            undo.pop().run();
                        }
                    } catch (RuntimeException failure) {
                        throw new IllegalStateException(NvimMongoHelper.message(e) + "\nSome changes before it are written, as taking them "
                            + "back failed: " + NvimMongoHelper.message(failure));
                    }
                }
                throw e;
            }
        }
        result.put("count", changes.size());
    }

    private static BsonDocument before(ClientSession session, BsonDocument change, int index) {
        BsonDocument document = NvimMongoHelper.collection(change).find(session, change.getDocument("filter")).first();
        if (document == null) {
            throw new IllegalStateException("Change " + (index + 1)
                + " matches no document: it was changed or deleted by somebody else");
        }
        return document;
    }

    private static void write(ClientSession session, BsonDocument change, int index, Deque<Runnable> undo) {
        MongoCollection<BsonDocument> collection = NvimMongoHelper.collection(change);
        if (change.containsKey("document")) {
            BsonDocument document = NvimMongoHelper.withId(change.getDocument("document"));
            collection.insertOne(session, document);
            undo.push(() -> collection.deleteOne(new BsonDocument("_id", document.get("_id"))));
            return;
        }
        BsonDocument old = before(session, change, index);
        BsonDocument id = new BsonDocument("_id", old.get("_id"));
        long matched;
        if (change.containsKey("update")) {
            matched = collection.updateOne(session, change.getDocument("filter"), change.getDocument("update")).getMatchedCount();
            undo.push(() -> collection.replaceOne(id, old));
        } else {
            matched = collection.deleteOne(session, change.getDocument("filter")).getDeletedCount();
            undo.push(() -> collection.insertOne(old));
        }
        if (matched != 1) {
            undo.pop();
            throw new IllegalStateException("Change " + (index + 1) + " was overtaken by somebody else's");
        }
    }
}
]=]
